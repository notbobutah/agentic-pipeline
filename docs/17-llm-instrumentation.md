# 17 — LLM Instrumentation

> Companion to [07 — Agents](07-agents.md) (§5 Agent Gateway, §6 Cost control) · Last updated: 2026-12-09

This document compares how five codebases manage LLM cost, choose models, detect failed model calls, fall back when a provider fails, and report usage. It then proposes one instrumentation contract they can all share.

The five codebases:

- **agentic-pipeline**, this repo. It is the reference for budgets and cost reporting.
- **crew-service**, the CrewAI processing service.
- **next-expona**, the Next.js app and admin server.
- **lumi-neo**, the Lumi chat and agent service.
- **fantasy**, the video pipeline: script writer, decider, render broker and voice. It is the reference for fallback behaviour.

Every finding cites `repo:path:line`. The review is read-only and was taken at these commits:

| Repo | Commit |
|---|---|
| agentic-pipeline | `fa56726` |
| crew-service | `8af078c` |
| next-expona | `a26da247` |
| lumi-neo | `b6e869b` |
| fantasy | `abcc3ee` |

Line numbers will drift after those commits.

---

## 1. Summary

| | agentic-pipeline | crew-service | lumi-neo | next-expona | fantasy |
|---|---|---|---|---|---|
| **Providers** | Anthropic (Claude Agent SDK) | Anthropic, OpenAI, xAI, plus a LiteLLM gateway and router | Anthropic SDK (Voyage for embeddings) | Anthropic SDK (11 call sites), OpenAI fetch, OpenAI Agents. Most LLM work is delegated to crew-service and lumi-neo. | xAI Grok (fetch) and the Anthropic SDK for text. Jev for decisions. xAI, Sogni and Seedance for images and video. Edge and xAI for voice. |
| **Wrapper that every call goes through** | Yes: one runner contract | Partial: `LLMConfig` / `llm_complete*` plus monkey-patches, but many bypasses | Yes for the main loop (`model-client.ts`); about 18 side calls use it without the loop's guards | No: each call site creates its own client | **Yes**: one `Llm` interface with `chat` and `structured`, used everywhere |
| **Hard spend cap** | Yes: `maxBudgetUsd` and `maxTurns` per role | No: only `max_iter`, `max_rpm` and time caps | No: 60 calls/min limiter on the chat loop only | No: plan caps exist but "the platform doesn't enforce" them | Per-run call caps on paid image and video (`SpendGuard`), plus a start meter. **No cap on LLM text.** |
| **Model choice** | One model from config | Environment variables per provider, crew and agent type; router fallback chains; per-request override in chat runners | Two hard-coded tiers (Sonnet and Haiku); the override hook is never wired | Environment variables with hard-coded defaults | Environment variables by role: the writer gets Claude Fable whenever `ANTHROPIC_API_KEY` is set; everything else uses Grok |
| **Real usage captured** | USD per task (`total_cost_usd`). No token counts. | Tokens per (job, model) via patches, priced locally | **No.** Usage is dropped; headless runs estimate chars/4 at Sonnet prices. | **No** for direct calls. Stores what upstream services report. | Yes at the seam: xAI reports USD in ticks; Anthropic usage is priced locally. **Most callers then drop it.** |
| **Failure detection** | Result `subtype`, JSON schema, `OK()` check, escalation event | Retry classified by matching error strings; `finish_reason == length` only logs a warning; guardrails | Everything collapses to `model_error`; `stop_reason` is never checked | None for truncation; Zod in some routes; errors mostly `console.*` | Refusal is its own class. Anthropic `max_tokens` throws (structured calls). xAI billing 403 is recognised. Zod plus one repair retry. A three-way render taxonomy. |
| **Fallback** | None | Router fallback chains; `llm_complete_json` fallback model | Muse XO falls back to deterministic synthesis | Keyword and template fallbacks | Anthropic server-side model fallback on refusal; schema-in-prompt fallback; render lanes; paid still fallback (opt-in); Edge→Grok voice; Grok↔Jev shadow; stub writer |
| **Where cost is persisted** | Event store (`ap.agent.task.completed.v1`), rolled up per work item | Nothing local; POSTs to next-expona `/api/crew-usage` | Nothing real (the `generation_runs.cost_usd` column is always NULL) | `crew_usage_metrics`, `scheduled_skill_runs`, `morning_briefs.token_usage`, `assist_usage_metrics` (tokens only) | **Nothing.** Log lines only; backlog items record `writtenBy`, not cost |
| **Metrics / tracing** | Telemetry lines per task | None (structlog) | None ("NO structured telemetry substrate") | Loki holds plain logs only; no LLM fields; no alert rules | Console logs; `decisions.jsonl` for shadow disagreements |

**The five most important problems:**

1. **Unmetered spend.** Every direct LLM call in lumi-neo and next-expona is unmetered: real usage is thrown away. In crew-service, streaming calls, raw xAI calls via httpx, OpenAI image and embedding calls, and any call outside a `JobTokenScope` are also unmetered. Spend on those paths does not appear in `/api/usage`. fantasy measures usage correctly at its seam, but the script writer, the decider and two of the three studio chat routes discard it, and nothing is stored.
2. **Wrong numbers where numbers exist.**
   - crew-service prices its gateway alias `claude-sonnet` at **gpt-4o rates**. The key matches no pricing entry and falls back to gpt-4o (`crew-service:crew_processing_service/utils/usage_reporter.py:905-937`).
   - lumi-neo headless runs count the input once across up to 8 rounds and always report cache reads as 0 (`lumi-neo:src/scheduled-skills/headless-runner.ts:99,119-120`).
   - next-expona's morning brief uses a flat rate of `totalTokens * 0.000003` (`next-expona:nextjs/app/api/morning-brief/persist/route.ts:147`).
3. **Truncation is mostly invisible.**
   - Only fantasy treats a cut-off answer as an error, and only for Anthropic structured calls. crew-service logs a warning. lumi-neo and next-expona never look at `stop_reason` / `finish_reason`.
   - lumi-neo's persona enrichment silently lost data for a day because of this (`lumi-neo:src/entity/persona-enrichment.ts:257-279`).
4. **No hard cost ceilings on LLM text** outside agentic-pipeline. fantasy caps its paid image and video calls per run but not its LLM calls. next-expona has LLM-spending routes with no authentication at all. See §4.4.
5. **Usage attribution merges workspaces.** `crew_usage_metrics` is keyed by (user, crew_type, month), so one user's runs in two workspaces collapse into a single row (`next-expona:nextjs/server/db/schema/crew-usage-metrics.ts:75`, `nextjs/app/api/crew-usage/route.ts:142`).

---

## 2. The reference: how agentic-pipeline instruments agents

The rest of this document compares the other services against this pattern.

### 2.1 Flow

```
config.yaml (agents.model, per-role maxTurns / maxBudgetUsd)
   │
   ▼
internal/agent  ──task.json──►  runner (Claude Agent SDK, one container per task)
   │                                │  query({ model, maxTurns, maxBudgetUsd, outputFormat: json_schema })
   │                                │  stdout JSONL progress ──► Store.AddTelemetry (per task)
   │                                ▼
   │◄──────── result.json { subtype, isError, structured, costUsd, turns, durationMs, errors }
   ▼
ap.agent.task.completed.v1 { taskId, conclusion, subtype, costUsd, turns, durationMs, errors }
   │
   ├─► work.State.CostUSD += costUsd       (per work item, per correlation)
   ├─► feed / `ap status` / timeline       ("agent cost so far: $x")
   └─► conclusion != success ──► escalate(...) with the errors
```

### 2.2 What makes it work

- **The budget is enforced by the SDK, not tracked afterwards.**
  - Each role has `maxTurns` and `maxBudgetUsd` (`demo/config.yaml:44-47`).
  - These are passed straight to `query()` (`runner/src/index.ts:65-66`).
  - When a task exceeds its budget, it ends with the subtype `error_max_budget_usd`. It cannot keep spending.
- **Cost comes from the provider, not from a local estimate.** `costUsd = final.total_cost_usd` (`runner/src/index.ts:95`).
- **Cost is reported even when the task fails.**
  - If the SDK throws after it has already emitted a result message, the runner still reports that result's subtype, cost and turns (`runner/src/index.ts:80-88`).
  - Error results write the cost too (`:99-101`).
- **Success means a usable result, not just "no exception".**
  - `Result.OK()` requires `subtype == "success"`, `!isError`, and a non-null structured output (`internal/agent/agent.go:71-73`).
  - The structured output is then checked against the role's JSON schema (`internal/work/planner.go:91-96`), and the plan against policy (`:111-123`).
- **Every task produces exactly one completion event.**
  - `AgentTaskCompleted` is published on both success and failure. It always carries `costUsd`, `subtype` and `errors` (`internal/work/planner.go:84-101`, `internal/session/orchestrator.go:462-474`).
  - A failure escalates with the joined errors.
- **Cost is attributed by design.**
  - Cost is a fold over events (`internal/work/state.go:295-298`), so it is per work item, per correlation, and replayable.
  - It is visible in `ap status` (`cmd/ap/main.go:444`), the feed (`internal/feed/feed.go:54,90`), and the plan render (`internal/work/render.go:49,115`).

### 2.3 Gaps in agentic-pipeline

These are already planned in doc 07; listed here so the comparison is fair.

- **Usage detail.**
  - No token counts are recorded: the SDK result also carries `usage` and per-model `modelUsage`, but they are dropped (`runner/src/index.ts:94-99`).
  - The completion event has no `model` field.
- **Budgets and routing.**
  - There is one model for every role (`demo/config.yaml:41`). Doc 07 §5 "Model routing" is not built.
  - The `ap.agent.budget.exceeded.v1` event and the H-PRJ-06 `cost-attribution` projector are catalogued (`docs/catalog/handlers.yaml:104`) but not implemented.
  - Budgets apply per task. Doc 07's per-work-item, per-team and per-tenant budgets are not built.
- **Event format and transport.**
  - `costUsd` is a float. The event model asks for money as a decimal string (`docs/03-event-model.md:238`).
  - There is no retry or backoff around the runner; a transient API failure becomes `agent-failed`.

---

## 3. Per-service findings

### 3.1 crew-service (Python, CrewAI, LiteLLM)

**Cost management**

- **Usage capture.** Usage is read from the API response, not estimated.
  - `token_accumulator.py` monkey-patches `litellm.completion` / `acompletion` (`crew_processing_service/utils/token_accumulator.py:450-532`).
  - `anthropic_capture.py` patches the Anthropic SDK `Messages.create` (`utils/anthropic_capture.py:118-175`).
  - Usage is bucketed per (job, model), including cache creation and cache reads (`token_accumulator.py:76-135,338-378`).
- **Pricing.**
  - There is a real per-model price table, `_PRICING_PER_1M` (`utils/usage_reporter.py:864-902`), with cache-aware costing: writes at 1.25× and reads at 0.10× (`:940-971`).
  - Two more flat-rate estimators also exist: `$0.000002/token` (`utils/performance_tracker.py:186-197`) and `$0.000005/token` (`usage_reporter.py:523-525`).
- **Prompt caching.**
  - Anthropic `cache_control` is added to system prompts of 4000 characters or more (`utils/prompt_cache.py:135-183`).
  - xAI calls send an `x-grok-conv-id` cache-affinity header (`utils/llmconfig.py:164-212`), but not on the `acomplete()` path (`:1211-1215`).
- **No budgets.**
  - The only limits are `max_iter`, `max_rpm` and `max_execution_time` (e.g. `crew_industry.py:1674`), plus router rpm/tpm limits (`competitor_profiling/llm_router_config.py:65-106`).

**Model choice**

- Environment variables:
  - Global: `LLM_PROVIDER` and per-provider `*_MODEL_NAME` (`utils/llmconfig.py:33-44,311,391,510`).
  - Per crew: `PERSONA_V3_MODEL`, `INDUSTRY_MODEL_NAME`, `EXTRACTION_JSON_MODEL`, …
  - Per agent type: `SPECIALIST_` / `SYNTHESIZER_` / `EXTRACTOR_MODEL` (`utils/agent_llm_config.py:50-103`).
- The LiteLLM Router has fallback chains (`competitor_profiling/llm_router_config.py:121-126`).
- Chat runners accept `config["model"]` from the request (`services/crew_content_edit_chat_runner.py:187`).
- **In gateway mode the alias map collapses Opus and Haiku to Sonnet** (`utils/llmconfig.py:104-110`). This removes the cheap tier and skews attribution. The map is duplicated three times (`:88-116`, `:1010-1033`, `:1160-1181`).
- Defaults contradict each other: `ANTHROPIC_MODEL_NAME` falls back to `claude-2` at `:391` but to `claude-sonnet-4-20250514` at `:1000`.

**Failure detection**

- **Retries.**
  - `retry_config.py` classifies errors by matching message text ("429", "rate limit", 5xx, timeout) and retries with backoff (`utils/retry_config.py:338-545`).
  - It **re-runs the whole `crew.kickoff()`**, so every token is spent again.
  - `llm_complete_json` retries with double the `max_tokens` and an optional fallback model (`utils/llmconfig.py:1392-1475`).
- **Truncation.** `finish_reason == "length"` only logs a warning (`utils/llmconfig.py:1117-1125,1239-1244`).
- **Unused validators.** `llm_metadata_validator.py` and `content_quality_validator.py` are never imported.
- **Failures that pass silently.**
  - When a Persona V3 guardrail raises an exception, the output is let through (`persona_v3_phases/phase_guardrails.py:275-280`).
  - ICP derivation caches `None`, so one failure is reused for the life of the process (`icp_derivation/stages/_common.py:53-57`).

**Reporting**

- `report_crew_usage` POSTs per-run totals to next-expona `/api/crew-usage` (`utils/usage_reporter.py:138-286`).
- The per-model breakdown and the `token_job_id` are computed locally but **not sent**.
- The reporter swallows every error and skips the POST silently when `SERVER_API_KEY` is unset (`:200-204,266-286`).

**Gaps**

- **Calls that are never counted.**
  - Calls outside a `JobTokenScope` are dropped (`token_accumulator.py:362-363`). That includes the chat runners and `main.py`.
  - Streaming is never captured (`token_accumulator.py:497-498`), and the chat runners stream.
  - The httpx path to xAI (`utils/grok_search_client.py:73-83`) and direct OpenAI image and embedding calls bypass both patches.
- **Misattribution.** The process-global job-id fallback lets concurrent jobs in one gunicorn worker charge each other's usage (`token_accumulator.py:143-158`).
- **Wrong prices.** The pricing fallback charges gpt-4o rates for unknown names, including the gateway's own `claude-sonnet` alias. `grok-4.5` is priced as `grok-4`.

### 3.2 lumi-neo (TypeScript, Anthropic SDK)

**Cost management**

- **Prompt caching** is done well on the main loop:
  - a breakpoint on the last tool (`src/orchestrator/model-client.ts:170-196,221`)
  - a breakpoint at the end of the static system half (`src/message-handler.ts:8207-8227`)
  - the guard retry appends after the cached prefix (`src/orchestrator/model-client.ts:57-71`).
  - `complete()` sets no breakpoints, and the cache hit rate is never measured.
- **Token counting** uses the paid `countTokens` endpoint, once per context block, hard-coded to the Sonnet model even for fast-tier calls (`src/context/token-counter.ts:35-45`).
- **Spend control.**
  - The only spend control is a per-pod, in-memory limiter of 60 calls per 60 s per (user, workspace, tier) (`src/orchestrator/rate-limit.ts:45-72`).
  - It is checked only inside `runStreamingLoop` (`src/orchestrator/streaming-loop.ts:129-144`).
  - About 18 side calls bypass it: enrichers, the brief composer, the ideas roles, Muse XO.
- **No USD or token budget** applies per run, user, day, or Overnight Watch run. Overnight Watch caps only counts (`src/ideas/overnight-watch-types.ts:288-302`).

**Model choice**

- `DEFAULT_MODELS = { strong: 'claude-sonnet-4-6', fast: 'claude-haiku-4-5' }` (`src/orchestrator/models.ts:22-25`).
- Chat, headless skills and Muse XO use `strong`. Everything else uses `fast`.
- A `modelConfig` override exists on many modules but is **never passed in production**.
- `industry-refinement` reads `DEFAULT_MODELS.fast` directly (`src/ideas/industry-refinement.ts:153`).
- There are no model environment variables and no fallback model.

**Failure detection**

- **Retries and timeouts.**
  - There is no HTTP retry or timeout code. The client is `new Anthropic({ apiKey })` with SDK defaults (`src/server.ts:901`).
  - Content-level checks retry once on a parse failure, e.g. `composeSectionJson` (`src/composer/strategic-brief/sections/scaffolding.ts:170-203`).
- **Error classification.** Every throw becomes `model_error` (`src/orchestrator/streaming-loop.ts:189-195`). Rate limits, overload (529), context length and auth errors cannot be told apart.
- **Truncation.**
  - `stop_reason` is mapped (`src/orchestrator/model-client.ts:270-276`) but **never read**. Chat drops it (`src/surface/session.ts:502-503`), and side calls ignore `message_end`.
  - Truncation surfaces only when it breaks JSON parsing (`src/orchestrator/model-json.ts:57-60`).
- **Fallback that counts as success.** Muse XO falls back to a deterministic synthesis and still counts as succeeded (`src/ideas/overnight-watch-runner.ts:964`). The only signal is a `[Fallback]` text prefix (`src/ideas/muse-xo-synthesis.ts:468-470`).

**Reporting**

- **Real usage is discarded.** `message_start` (which carries input and cache usage) and the final usage are ignored (`src/orchestrator/model-client.ts:279-281`). `complete()` returns text only (`:210-214`).
- **Headless estimate.**
  - Headless runs estimate cost as chars/4 at a hard-coded "approximate, Sonnet-class" price (`src/scheduled-skills/headless-runner.ts:35-40,119-120,163-170`).
  - The estimate is POSTed to next-expona `scheduled_skill_runs` and shown to users as "Cost $x".
  - A run that throws reports `costUsd: 0` (`:199-204`).
- **Unused columns.** `assist.generation_runs.tokens` and `cost_usd` exist (`migrations/20260618133000_add_generation_runs.sql:21-22`) but nothing populates them.
- **No telemetry.** The code says so itself (`src/orchestrator/guarded-loop.ts:184-199`).

### 3.3 next-expona (Next.js, admin-server)

**Direct calls**

- **11 Anthropic call sites with no shared wrapper.** Each copies its own `getAnthropicClient()`. Examples:
  - `nextjs/server/utils/intelligence-edges-inferred.ts:847-866`
  - `nextjs/app/api/content/briefs/[briefId]/generate/route.ts:113-118`
  - `nextjs/app/api/blog/seo/generate/route.ts:87-93`
- **Two OpenAI paths:**
  - a raw OpenAI `fetch` with `gpt-4o-mini` (`nextjs/app/api/chat/execute/route.ts:31-42`)
  - an OpenAI Agents run with a caller-supplied model, defaulting to `gpt-5` (`admin-server/app/api/composio/execute-agent/route.ts:28,91-107`).
- **Model choice** is only `ANTHROPIC_HAIKU_MODEL` (default `claude-haiku-4-5-20251001`) and `ANTHROPIC_MODEL` (default `claude-sonnet-4-5`). Neither is in `.env.example`.
- **No usage is recorded** for any direct call, no `stop_reason` check exists, and no retries or timeouts are set.
- **Some calls run on page reads.** Haiku calls fire inside GET handlers: intelligence-index, workspace-health and intelligence-edges (`nextjs/app/api/assist/intelligence-index/route.ts:70`).

**Usage the app stores for other services**

| Table | Written by | Contents | Key / attribution |
|---|---|---|---|
| `crew_usage_metrics` | crew-service → `POST /api/crew-usage` | tokens, jobs, failed jobs, LLM calls, Exa searches, seconds, `estimated_cost_usd` | (user, crew_type, month); the `workspace_id` from the first insert sticks |
| `assist.assist_usage_metrics` | expona-assist | tokens including cache read/write, conversations, messages. **No cost.** | (user, month) |
| `scheduled_skill_runs` | lumi-neo callback | per-run tokens and `cost_usd` (from the chars/4 estimate) | user, workspace, task |
| `morning_briefs.token_usage` | the app itself | tokens, plus cost at a flat rate | brief |
| `crew_runs.metrics_json` | final event of the persona-chat stream | unstructured | run |

- **Display.** `GET /api/usage` merges these tables for the settings Usage page (`nextjs/app/api/usage/route.ts`; `nextjs/components/settings/sections/UsageSection.tsx`). Cost appears for crews only.
- **Telemetry fails silently.**
  - `/api/crew-usage` returns 200 even when the write fails (`nextjs/app/api/crew-usage/route.ts:156-159`).
  - The crew-events webhook coerces payloads that fail validation instead of rejecting them.

**Security-relevant spend.** These routes spend LLM money with no authentication. The Clerk middleware protects only `/(dashboard)` and `/admin` (`nextjs/proxy.ts:17-20`).

- `nextjs/app/api/chat/execute/route.ts`
- `nextjs/app/api/blog/seo/generate/route.ts`
- `nextjs/app/api/blog/geo/generate/route.ts`
- `nextjs/app/api/persona-archetypes/match-intent/route.ts`
- `nextjs/app/api/consumer-archetypes/match-intent/route.ts`
- `nextjs/app/api/marketing/persona-chat/stream/route.ts`, which is limited only per IP in memory and accepts a client-supplied `history` of any length.

This should be checked against any upstream auth (ingress, API gateway) before treating it as exposed. **Nothing in the repo gates these routes.**

### 3.4 fantasy (TypeScript, xAI and Anthropic, video pipeline)

fantasy is the only codebase here that treats fallback as a design problem. Its comments record why each fallback exists and which real incident caused it. Its weakness is the opposite of crew-service's: the measurement is right, but the numbers go nowhere.

**The seam**

- **One interface.** All LLM work goes through `Llm` with two methods: `chat` (streamed) and `structured<T>` (Zod-validated). Usage is part of the return value (`src/llm/types.ts:16-37`).
- **Two adapters.**
  - `xaiLlm` uses raw fetch with streaming (`src/llm/xai.ts`).
  - `anthropicLlm` uses the SDK's beta streaming (`src/llm/anthropic.ts`).
- **Every call streams, structured ones included.** Unstreamed, node's fetch gave up after five minutes waiting for headers while grok-4.7 was still reasoning (`src/llm/xai.ts:14-19`). Anthropic streams because thinking counts against `max_tokens`.
- **Only scripts use the SDK directly.** Everything else, including the studio routes, goes through the seam (`web/app/api/compose/chat/route.ts:50`, `web/app/api/script-chat/route.ts:88`, `web/app/api/shot-chat/route.ts:90`).
- **Every studio API needs a session.** `web/proxy.ts` returns 401 to an API call without one. The exempt paths have their own secrets or signatures. This is unlike next-expona §3.3.

**Cost management**

- **xAI cost is reported by the vendor.**
  - The adapter asks for `stream_options.include_usage` and reads `cost_in_usd_ticks`, where 1e10 ticks = $1 (`src/llm/xai.ts:7-9,28,40-46,68,92`).
  - The tick rate was checked against the price list (`:7-9`).
  - This is the most trustworthy cost figure of any of the five codebases.
- **Anthropic cost is computed locally.**
  - It comes from a hard-coded `PRICE` table (`src/llm/anthropic.ts:22-29`).
  - An unknown model gets **no** USD figure rather than a wrong one, which is the right behaviour (§5.6).
  - Cache-read and cache-write tokens are not priced. No `cache_control` is set, so this costs nothing today.
- **The writer's model choice is a cost decision.**
  - The comment records a side-by-side test: Fable cost $0.90 a film against $0.07 for Grok at low effort (`src/llm/index.ts:9-20`).
  - But the writer moves to Fable whenever `ANTHROPIC_API_KEY` is set (`:36`). The render config takes the opposite stance: "XAI_API_KEY being set is not consent to spend it" (`src/config.ts:344-345`). Having a key present silently multiplies writer cost by up to about 13×.
- **Per-call output ceiling.** Anthropic `max_tokens` is raised to at least 64,000 on every call (`src/llm/anthropic.ts:18-19`), because Fable's thinking counts against it. Only what is written is billed, but one runaway Fable call can still write 64K output tokens (about $2.56 at the table's $40/M).
- **Paid media is capped; LLM text is not.**
  - `SpendGuard` caps each xAI image and video renderer per run, with a running USD total from vendor ticks (`src/providers/xai.ts:52-72,109-120,149-173`).
  - The defaults are `XAI_MAX_IMAGE_CALLS=16` and `XAI_MAX_VIDEO_CALLS=8`.
  - The Sogni start meter is shared across processes through Postgres (`src/providers/sogni-budget.ts`).
  - **No equivalent exists for LLM calls.**
- **The shadow decider doubles decision spend.** When `JEV_API_KEY` is set, every decision is also asked of the other decider in the background (`src/decide/index.ts:27-54`). The shadow's usage is not recorded.

**Model choice and fallback**

| Layer | Behaviour | Where |
|---|---|---|
| Provider pick | `LLM_PROVIDER`, otherwise xAI if its key exists, otherwise Anthropic. The writer role prefers Anthropic (Fable, high effort); `WRITER_PROVIDER=xai` reverts it. | `src/llm/index.ts:35-58` |
| No key | Callers fall back to the stub writer. Refill **refuses** to queue stub scripts, so a stub never publishes. | `src/config.ts:189-190`, `src/pipeline/refill.ts:38` |
| Refusal (Anthropic) | Beta `server-side-fallback-2026-07-01` with `fallbacks: 'default'`: a refusal is retried server-side on the category's default model before `LlmRefusal` is thrown | `src/llm/anthropic.ts:20,40-50,67` |
| Schema too complex (Anthropic) | When constrained decoding is rejected ("schema is too complex" or the grammar times out), the schema goes into the prompt, Zod checks the reply, and there is one repair retry with the errors | `src/llm/anthropic.ts:74-95` |
| Story step fails | The writer carries on without a story (`.catch(() => undefined)`) | `src/script/writer.ts:432-435` |
| Draft quality | Exactly **one** rewrite for anachronisms, unfinished stories or a missing owner, "never a loop". A second failure is reported, not retried. | `src/script/writer.ts:445` |
| Decider | Grok is primary. Jev shadows it, and disagreements go to `decisions.jsonl`. `DECIDER=jev` swaps them. Jev retries 429 and 529 up to 4 times with exponential backoff. | `src/decide/index.ts:1-54`, `src/decide/jev.ts:37-42` |
| Render | A broker over lanes, cheapest first (`sogni,seedance,xai`). It moves to the next lane **only** on that vendor's out-of-funds signal, and hands the next lane only the shots not already on disk. | `src/providers/broker.ts`, `src/config.ts:300-321` |
| Refused stills | xAI redraws a still that Sogni refused. **Opt-in** (`STILL_FALLBACK=xai`) and capped at 6 a run. | `src/config.ts:338-349` |
| Voice | Edge TTS, falling back to xAI TTS with a fixed voice per fixer. The fallback is logged. | `src/providers/xai-tts.ts:75-94`, `src/config.ts:328-330` |
| Daily improve or retitle step fails | The episode publishes as it stands, with a log line | `src/pipeline/daily.ts:142-146,181-184` |

The broker's taxonomy is worth adopting everywhere (`src/providers/broker.ts:20-26`):

| Outcome | Meaning | Action |
|---|---|---|
| out of funds | the vendor will not start the work | try the next lane |
| failed | the work was attempted and went wrong | stop and say so |
| deferred | the hour's budget is spent | come back later |

The comment explains why the three must stay separate. "Conflating the first two spends the next lane's money on a bug; conflating the first with the third hides a dry account behind a retry."

Out-of-funds detection is per vendor, so one vendor's message can never close another vendor's lane (`:52-69`).

**Failure detection**

- **Refusal is a distinct error class**, `LlmRefusal`:
  - Anthropic: `stop_reason == 'refusal'` (`src/llm/anthropic.ts:50,67`).
  - xAI: `finish_reason == 'content_filter'` (`src/llm/xai.ts:94`).
  - The compose route maps it to HTTP 422, separate from other failures (502) (`web/app/api/compose/chat/route.ts:52-55`).
- **Truncation**
  - Anthropic structured calls throw on `stop_reason == 'max_tokens'` (`src/llm/anthropic.ts:68`).
  - Anthropic `chat` does not check it.
  - xAI checks for empty content (`src/llm/xai.ts:125`) but never `finish_reason == 'length'`. A truncated structured reply surfaces only as a JSON or Zod parse error.
- **Billing**
  - The xAI 403 "credits / spending limit" error becomes a plain sentence (`src/llm/xai.ts:52-60`, `src/providers/xai.ts:82-86`).
  - The broker relies on that sentence to close the lane.
- **Retries and timeouts**
  - The LLM seam has **no retries and no timeouts**: the Anthropic SDK runs on defaults, and xAI fetch has no `AbortSignal`.
  - Only Jev retries (on 429 and 529).
  - A 429 or 5xx from Grok fails the caller straight away.
- **Silent catches**
  - The story step, the progression score and the shot judge all use `.catch(() => undefined)` (`src/script/writer.ts:434,488,498`).
  - When the decider fails, the quality judgements are **skipped without a log line**, and the draft ships with fewer warnings than it should.
  - The compose route's cast reading does the same (`web/app/api/compose/chat/route.ts:42`).

**Reporting**

- **Where usage is logged.** Only the adapters log it: `anthropic <model>: in+out tok ≈ $x` and `xai <model>: …`. They log only when a logger is passed. The writer gets `console.log` (`src/config.ts:189`). The decider is built with a silent logger (`src/decide/index.ts:48`).
- **Callers that discard usage**
  - the writer: `ask` returns `.value` only (`src/script/writer.ts:409`), and so does the story call (`:433`)
  - `script-chat` and `shot-chat` (`{ value }` only)
  - the decider's consumers (cast, judge, progression).
- **Callers that keep usage**
  - `compose/chat` returns it to the browser but stores nothing.
  - The screenplay tool sums it (`src/script/screenplay.ts:318-350`).
  - `scripts/name-subject.ts` totals USD.
- **Nothing is persisted.**
  - Backlog items record `writtenBy` (for example `xai:grok-4.3 (compose)`) and `attempts`, but no tokens or cost.
  - No migration has a usage or cost column.
  - The cost of an episode, which is writer plus decider plus renders plus voice, cannot be reconstructed after the run. The media renderers' `SpendGuard` totals exist only in the log.
- **Served model vs priced model.** With server-side fallback on, a refusal can be served by a different model than the one requested. `usageOf(model, …)` still prices it at the **requested** model's rate, and the log names the requested model (`src/llm/anthropic.ts:24-29,71`). `response.model` is never read.

---

## 4. Cross-cutting analysis

### 4.1 Where the money goes but is not seen

| Path | Unmetered because |
|---|---|
| lumi-neo chat, side calls, Overnight Watch | usage is discarded in `model-client.ts` |
| next-expona direct Anthropic and OpenAI calls | usage is discarded at every call site |
| crew-service chat runners (streaming) | the patches skip streams; no `JobTokenScope` |
| crew-service Grok search and the "gemini_*" tools via the shim | raw httpx calls |
| crew-service image generation and embeddings | direct OpenAI SDK calls |
| lumi-neo `countTokens` | a paid call per context block per turn, never counted |
| crew-service whole-crew retries; lumi-neo guard re-runs and JSON retries | they are counted (crew) or not counted at all (lumi), but never flagged as retry spend |
| fantasy writer, decider, script-chat and shot-chat | the seam returns usage; the callers drop it |
| fantasy shadow decider | runs every decision twice in the background; its usage is never kept |
| fantasy per-episode total (LLM plus media) | `SpendGuard` totals and adapter usage exist only in log lines; nothing is stored |

### 4.2 Failure taxonomy (what each service can tell apart today)

| Failure | agentic-pipeline | crew-service | lumi-neo | next-expona | fantasy |
|---|---|---|---|---|---|
| Budget or turn cap reached | ✅ subtype | — | round cap only | — | ✅ media `SpendGuard` and start meter (`deferred`); ❌ LLM |
| Rate limit (429) / overloaded (529) | ❌ becomes `agent-failed` | ⚠️ by message text | ❌ `model_error` | ❌ | ⚠️ Jev only (retried); Grok and Claude fail straight away |
| Context window exceeded | ❌ | ❌ | ❌ | ❌ | ❌ |
| Auth / quota (401/403) | ❌ | ❌ (the Gemini 403 was once logged as "found 0") | ❌ | ❌ | ✅ xAI billing 403 named; per-vendor out-of-funds patterns close render lanes |
| Refusal | n/a | ❌ | ❌ | ❌ | ✅ `LlmRefusal` (HTTP 422 in compose), with server-side model fallback first |
| Truncated output (`max_tokens` / `length`) | n/a (Agent SDK) | ⚠️ warning only | ❌ | ❌ | ⚠️ Anthropic structured throws; Anthropic chat and xAI do not check |
| Malformed output (schema) | ✅ JSON schema | ✅ Pydantic, guardrails | ✅ Zod in most places | ⚠️ some routes | ✅ strict JSON schema plus Zod; one repair retry |
| Silent fallback | — | ⚠️ several | ⚠️ Muse XO counts as success | ⚠️ keyword and template fallbacks | ⚠️ the story, progression and judge steps skip silently on error; paid fallbacks (voice, stills) are logged |

### 4.3 Pricing

There are six pricing mechanisms across the services, and none of them agree with the others:

- crew-service per-model table: correct design, with fallback bugs
- lumi-neo: Sonnet-only constants
- next-expona: a flat `3e-6` per token
- crew-service: two further flat rates
- fantasy:
  - xAI: **vendor-reported** USD ticks, the only figure here that cannot be wrong about price
  - Anthropic: a local table that returns no figure for an unknown model

No shared table exists, so the numbers cannot be checked against each other. fantasy shows the preferred order: trust the vendor's reported cost first, then a maintained table, and never a fallback model's price.

### 4.4 Ceilings

- **Spend capped before it happens:**
  - agentic-pipeline (USD per agent task)
  - fantasy, for paid media only (calls per run, starts per hour).
- Everywhere else, and for fantasy's LLM text, the worst case for a runaway loop or an abusive client is bounded only by:
  - call-count limits
  - in-memory per-pod or per-IP rate limits
  - `max_tokens` (64K per call in fantasy's Anthropic adapter)
  - provider-side account limits.

### 4.5 Fallback patterns compared

| Pattern | Who does it | Verdict |
|---|---|---|
| Fall back to another model on a transport error | crew-service (LiteLLM router), fantasy (Anthropic server-side, on refusal) | Keep it, but log the served model and price it at that model's rate |
| Fall back to another vendor on a dry account | fantasy render broker | **Adopt.** Out of funds ≠ failed ≠ deferred, and the next lane never re-buys finished work |
| A degraded non-LLM answer | lumi-neo (Muse XO), next-expona (keyword or template), fantasy (stub writer) | Only if marked. fantasy's refill refuses stub scripts; Muse XO counts as success |
| One repair retry with the validation errors | fantasy (Anthropic schema), lumi-neo (`composeSectionJson`), crew-service (`llm_complete_json`) | Adopt, capped at one. fantasy's "exactly one rewrite, never a loop" is the rule |
| Re-run the whole job | crew-service (`retry_crew_task`), lumi-neo (guard re-run) | Avoid: it re-spends every token; retry the failing call |
| Shadow a second model and log disagreements | fantasy (Grok and Jev) | Adopt for evaluating model changes (doc 07 §7), with its own budget and usage records |
| Paid fallback switched on by a key being present | fantasy writer (Fable via `ANTHROPIC_API_KEY`) vs fantasy stills (explicit `STILL_FALLBACK=xai`) | Require an explicit opt-in, as fantasy's render config already argues |

---

## 5. Target design: one instrumentation contract

The aim is for every LLM call, in any service, to produce the same record. That record should flow into one place, and spend should be capped before it happens. The design follows this repo's event conventions (doc 03): money as a decimal string, attribution in the envelope, and one completion event per unit of work.

### 5.1 The `LLMCall` record

```jsonc
{
  "callId": "llm_01J…",              // ULID
  "service": "lumi-neo",             // crew-service | next-expona | lumi-neo | agentic-pipeline
  "feature": "persona-enrichment",   // stable call-site name; the unit for dashboards
  "attribution": { "tenantId": "…", "orgId": "…", "workspaceId": "…", "userId": "…",
                   "jobId": "…", "runId": "…", "correlationId": "…" },
  "provider": "anthropic",           // anthropic | openai | xai | voyage | …
  "requestedModel": "claude-haiku-4-5",
  "servedModel": "claude-haiku-4-5-20251001",   // from the response, never assumed
  "route": { "tier": "fast", "viaGateway": false, "fallbackFrom": null, "attempt": 1 },
  "usage": { "inputTokens": 0, "outputTokens": 0, "cacheReadTokens": 0, "cacheWriteTokens": 0 },
  "cost": { "amount": "0.004210", "currency": "USD", "priceTableVersion": "2026-12-01" },
  "outcome": "ok",                   // see 5.3
  "stopReason": "end_turn",          // end_turn | max_tokens | tool_use | stop_sequence | refusal | …
  "latencyMs": 1834, "ttftMs": 412, "streamed": true,
  "error": null                      // { class, httpStatus, providerRequestId, message≤500 }
}
```

- **Rule 1.** Usage comes from the provider response: the streaming `message_start` and `message_delta` events, the `usage` field, or the Agent SDK `modelUsage`. A chars/4 estimate is allowed only when the provider returned nothing, and it must set `"usageSource": "estimated"`.
- **Rule 2.** A record is written for **every** attempt, including failed ones and retries. A failed attempt that streamed tokens still costs money.

### 5.2 One wrapper per language

| Language | Where it lives | Replaces |
|---|---|---|
| TypeScript | a small shared package (e.g. `@expona/llm`) used by lumi-neo, next-expona and fantasy. **Start from fantasy's `Llm` seam** (`src/llm/`): streaming everywhere, usage in the return type, `LlmRefusal`, vendor-reported xAI cost. Add record emission, retries and the truncation check to it. | `model-client.ts` usage drop; the 8 copied `getAnthropicClient()` in next-expona |
| Python | `crew_processing_service/utils/llm_call.py`, used inside `llm_complete*` and the token accumulator | the patchwork of patches; the httpx and direct-SDK bypasses |
| Go / Agent SDK | `runner/src/index.ts` | already close; add usage, `modelUsage` and the model |

The wrapper is responsible for these things, in order:

1. **Attribution.** Take it from an async context (`AsyncLocalStorage` in TypeScript, contextvars in Python). Never use a process global. That fixes the crew-service concurrent-job drift.
2. **Budget check before the call.** See §5.4.
3. **Explicit `timeout` and `maxRetries`.**
4. **Classified retries.** Retry only `rate_limit`, `overloaded` and `transient`, with jittered backoff that honours `retry-after`.
5. **Usage capture, streaming included.**
6. **`stopReason` check.** `max_tokens` becomes the outcome `truncated`, which callers must handle and which is never silent.
7. **Pricing** from the shared table.
8. **Record emission.**

Direct SDK construction outside the wrapper should fail lint, with an allow-list for `scripts/`.

### 5.3 Failure classes

| `outcome` / `error.class` | Detect by | Retry? | Fallback model? | Alert? |
|---|---|---|---|---|
| `ok` | — | — | — | — |
| `truncated` | `stop_reason == max_tokens` / `finish_reason == length` | Once, with a higher `max_tokens` (only if the schema needs the whole output) | No | Rate > 2% per feature |
| `invalid_output` | Schema / Zod / Pydantic fails | Once, with a repair prompt | Optional | Rate > 5% per feature |
| `refusal` | `stop_reason == refusal` or a refusal guardrail | No | No | Any |
| `rate_limited` | 429 / SDK `RateLimitError` | Yes, with backoff and `retry-after` | After N attempts | Sustained |
| `overloaded` | 529 / `overloaded_error` | Yes | Yes (same tier, other provider or model) | Sustained |
| `context_exceeded` | 400 with a context-length message / SDK error type | No | Larger-context model only if configured | Any |
| `auth` | 401 / 403 not about billing | No | No | **Page** |
| `out_of_funds` | Billing 403 / 402 / `insufficient_quota`, matched **per vendor** (fantasy `OUT_OF_FUNDS`) | No | Yes: next vendor lane, only for work not already done | **Page** |
| `transient` | 5xx, network, timeout | Yes | After N attempts | Sustained |
| `budget_exceeded` | Pre-check or SDK `error_max_budget_usd` | No | Downgrade tier if policy allows | Per policy |
| `deferred` | Our own rate window is spent (fantasy start meter) | Later, not now | No | If it persists past a run |
| `fallback_used` | The wrapper served a non-LLM or alternative answer | — | — | Count it; never report it as `ok` |

**Rule 3.** Fallbacks are visible. These must all mark the result `fallback_used`, not success:

- Muse XO's deterministic synthesis
- the keyword matching in match-intent
- the template summaries
- fantasy's skipped story or judge steps.

**Rule 4.** Keep out-of-funds, failed and deferred apart (fantasy `src/providers/broker.ts:20-26`).

- Only `out_of_funds` moves work to another vendor.
- `failed` stops and reports.
- `deferred` waits.

Treating a bug as out of funds spends the next vendor's money on the same bug. Treating out of funds as deferred hides a dry account behind retries.

### 5.4 Budgets and ceilings

Adopt this repo's model: **budgets are enforced before and during a call, not just reported afterwards.**

| Scope | Mechanism | Where |
|---|---|---|
| Per call | `max_tokens` from the feature registry, plus an input-size cap | wrapper |
| Per run / job | USD ceiling. The Agent SDK has `maxBudgetUsd`; for raw calls the wrapper keeps a per-run total in the context and refuses calls that would exceed it | wrapper |
| Per user / workspace / day | Redis counters in USD (not call counts), shared by all pods | wrapper (replaces the in-memory limiters) |
| Per plan / tier | The `apiCallsMonthlyMax` and plan caps in `nextjs/utils/plan.ts`, enforced against the ledger | next-expona |
| Anonymous routes | Authentication, or a hard per-IP USD cap in Redis | next-expona |
| Paid fallbacks | Explicit opt-in plus a per-run cap. A key being present is not consent to spend (fantasy `STILL_FALLBACK`, `SpendGuard`). | wrapper and config |

When a budget is hit, the service emits a `budget_exceeded` record and an `ap.agent.budget.exceeded.v1`-style event. It then either fails clearly or downgrades a tier, depending on the feature's policy.

### 5.5 Model selection policy

Replace the scattered environment variables, hard-coded constants and the alias map with **one feature registry per service**, loaded from config:

```yaml
# llm-features.yaml (per service; overridable by env for emergencies)
persona-enrichment:  { tier: fast,   maxTokens: 8192, schema: PersonaEnrichment, budgetUsd: 0.05 }
strategic-brief:     { tier: strong, maxTokens: 2048, schema: BriefSection,      budgetUsd: 0.20 }
chat-turn:           { tier: strong, maxTokens: 4096, budgetUsd: 0.50, fallbackTier: fast }
tiers:
  strong: { primary: anthropic/claude-sonnet-4-6, fallback: [openai/gpt-5] }
  fast:   { primary: anthropic/claude-haiku-4-5,  fallback: [xai/grok-4-fast] }
```

- Every record logs both the **requested** model and the **served** model.
- A gateway alias that maps Haiku to Sonnet becomes visible as a mismatch between the two, instead of a silent cost change.
- A routing change is a config diff that can be reviewed. Doc 07 §7's offline replay can then evaluate it before rollout.

### 5.6 Reporting pipeline

```
wrapper ──LLMCall──► (async, buffered, at-least-once) ──► llm_calls (append-only, Postgres in next-expona)
                                                         │
                     ┌───────────────────────────────────┼──────────────────────────────┐
                     ▼                                   ▼                              ▼
       usage rollups (by workspace/user/feature/day)   Prometheus/OTel metrics      Loki (structured JSON line
       → /api/usage, billing, plan enforcement         llm_calls_total{service,      per call; promtail extracts
                                                        feature,model,outcome},       service/feature/model/outcome)
                                                        llm_cost_usd_total, latency
```

- **The ledger is append-only and per call.** Rollups are derived from it, the way this repo derives `State.CostUSD` from events. This fixes the merged-workspace upsert bug, because nothing is upserted into a monthly row at write time.
- **Telemetry must not fail the caller, but it must not be lost either.** Buffer the records and retry delivery, and count dropped records as a metric. Today `/api/crew-usage` returns 200 on a failed write and the crew reporter swallows errors.
- **One shared price table** (`llm-pricing.yaml`, versioned, maintained from the providers' published pricing). Every service either reads it or asks the ledger to price on ingest. Unknown models are priced as `null` with an alert, **never** at a fallback model's rate.
- **Alerts** (the Prometheus rules are empty today):
  - daily spend over budget, per service and feature
  - `auth` or `quota` errors (page)
  - truncation or invalid-output rate by feature
  - fallback rate
  - records arriving with no attribution
  - unknown-model pricing.

---

## 6. Observations

These are observations from the study, grouped by theme. Where a gap is clear, each row says what a change would involve. Nothing here is scheduled: this document is a study, not a work plan. Findings for fantasy, a live project that changes daily, describe commit `abcc3ee` and may already be out of date.

### 6.1 Unseen spend and wrong numbers

| # | Repo | What a change would involve |
|---|---|---|
| 1 | next-expona | Add auth, or a Redis per-IP USD cap, to the six unauthenticated LLM routes (§3.3). Cap `history` length on the marketing persona-chat stream. |
| 2 | lumi-neo | In `model-client.ts`, capture `message_start.message.usage` and the final `message_delta.usage`, and return usage and `stopReason` from `stream()` and `complete()`. Replace the headless chars/4 estimate with the summed real usage, including on exceptions. |
| 3 | crew-service | Fix `_pricing_key_for_model`: map gateway aliases (`claude-sonnet`, `openai/claude-sonnet`) to real keys, and return "unknown" instead of gpt-4o. Add `grok-4.5`. Send the per-model breakdown and the job id in the `/api/crew-usage` payload. |
| 4 | all | Treat `max_tokens` / `length` as a failure class (`truncated`) at every call site that parses structured output. In fantasy, add the check to Anthropic `chat` and to both xAI paths. |
| 4a | fantasy | Keep the usage the seam already returns. The writer (`ask` and the story call), the decider consumers, and the script-chat and shot-chat routes should collect `usage` and store it on the backlog item as `{ model, inputTokens, outputTokens, usd }` per step, next to `writtenBy`. Add the media renderers' `SpendGuard` totals, so an episode's full cost is on record. |

### 6.2 Toward one contract

| # | Repo | What a change would involve |
|---|---|---|
| 5 | next-expona | `llm_calls` ledger table and an ingest endpoint. Rollups by workspace, user, feature and day. Change `/api/usage` to read the rollups. Stop the `crew_usage_metrics` upsert from collapsing workspaces (add `workspace_id` to the key, or retire it in favour of the ledger). |
| 6 | lumi-neo, next-expona | Shared TypeScript wrapper (§5.2). Move the 11 direct next-expona call sites and the about 18 lumi-neo side calls onto it. Set explicit timeouts and retries. Classify errors using the SDK error types. |
| 7 | crew-service | Replace the process-global job id with contextvars propagated into sub-crews. Instrument streaming. Route the httpx xAI calls and the OpenAI image and embedding calls through the wrapper. Retry the single LLM call instead of the whole `kickoff()`. |
| 8 | all | Shared `llm-pricing.yaml`. Delete the flat-rate estimators (crew-service ×2, next-expona morning brief, lumi-neo Sonnet constants). |
| 9 | agentic-pipeline | Record `usage`, `modelUsage` and the model in `result.json` and `ap.agent.task.completed.v1`. Express money as a decimal string. Implement the H-PRJ-06 cost-attribution projector and `ap.agent.budget.exceeded.v1`. Retry the runner on `rate_limited` and `overloaded`. |
| 9a | fantasy | Add explicit timeouts (an `AbortSignal` on the xAI fetch; `timeout` and `maxRetries` on the Anthropic client). Retry Grok and Claude on 429, 529 and 5xx the way Jev already does. Read `response.model`, and price and log the **served** model when Anthropic's server-side fallback answers. Replace the silent `.catch(() => undefined)` on the story, progression and judge steps with a logged `fallback_used`, so a draft that skipped its judgement says so. |

### 6.3 Control and visibility

| # | Repo | What a change would involve |
|---|---|---|
| 10 | all | Feature registry (§5.5) and tier-based model routing with logged requested and served models. Remove the gateway alias collapse in crew-service, or make it explicit per tier. |
| 11 | all | Redis USD budgets per run, workspace and day. Enforce plan caps. |
| 12 | next-expona (grafana-stack) | OTel/Prometheus LLM metrics. Promtail extraction of `service`, `feature`, `model`, `outcome`. A spend-and-failure dashboard. The alert rules from §5.6. |
| 13 | lumi-neo | Mark Muse XO fallback as `fallback_used`. Measure prompt-cache hit rate from `cache_read_input_tokens`. Replace the per-block `countTokens` calls with a single call or a local estimate. |
| 14 | crew-service | Delete the dead validators or wire them in. Deduplicate the alias map. Fix the conflicting `ANTHROPIC_MODEL_NAME` defaults. |
| 15 | fantasy | Add a per-run USD cap for LLM text, like `SpendGuard` for media, so a runaway 64K Fable call cannot repeat unchecked. Make the Fable writer an explicit opt-in (`WRITER_PROVIDER=anthropic`) instead of following key presence, matching the stance of the render config. Give the shadow decider its own budget and record its usage. |
| 16 | all | Adopt fantasy's broker taxonomy (out of funds / failed / deferred) in the shared wrappers, starting with crew-service's router fallbacks. |

---

## Appendix A: model IDs referenced (at the surveyed commits)

| Service | Models |
|---|---|
| agentic-pipeline | `claude-opus-5-5` (config) |
| lumi-neo | `claude-sonnet-4-6`, `claude-haiku-4-5`, `voyage-3-large` |
| next-expona | `claude-haiku-4-5-20251001`, `claude-sonnet-4-5`, `gpt-4o-mini`, `gpt-5` (admin agent default), `gpt-4o` (hard-coded on probe records), `gpt-4` (legacy CrewAI schema default) |
| crew-service | Anthropic: `claude-sonnet` (gateway alias), `claude-sonnet-4`/`-4-5`/`-4-6`, `claude-opus-4-6`, `claude-haiku-4-5`, `claude-2`. OpenAI: `gpt-4o`, `gpt-4o-mini`, `gpt-5`, `gpt-5-mini`, `dall-e-3`, `gpt-image-1`, `text-embedding-3-small`/`-large`, `whisper-1`. xAI: `grok-4.5`, `grok-4-fast`, `grok-fast`, `grok-imagine-*`. Gemini aliases now routed to Grok. Groq, Venice and Cerebras branches look unused. |
| fantasy | Text: `grok-4.3` (default), `grok-4.7` (Grok writer), `claude-fable-5-2` (writer when the Anthropic key is set), `claude-opus-5` (Anthropic default), with `claude-opus-5-5`, `claude-sonnet-5` and `claude-haiku-4-5` in the price table. Media: `grok-imagine-image-quality`, `grok-imagine-video-1.5`, Sogni `krea-2-turbo` / `ltx25` / `qwen-2512`, Seedance `seedance-2-0`. Voice: Edge TTS, xAI TTS. Decisions: Jev (`JEV_MODEL`). |

## Appendix B: method

- Each repo was surveyed by a read-only search across its source, migrations, deploy manifests and docs. The questions were: providers, cost management, model choice, failure detection, reporting, and gaps.
- fantasy was read directly, adding fallback behaviour as a question:
  - the LLM seam (`src/llm/`)
  - the decider (`src/decide/`)
  - the render broker and providers
  - the writer, the daily pipeline, the studio routes and their auth proxy.
  Every fantasy citation was checked against the file at `abcc3ee`.
- These high-impact claims were then re-checked by hand against the code:
  - the lumi-neo usage drop
  - the crew-service pricing fallback and its keys
  - the crew-service global job id
  - the `crew_usage_metrics` upsert key and the swallowed error
  - next-expona route auth and the flat-rate estimate.
- Absence claims ("no X") mean a targeted search found nothing. They can miss code that is generated or loaded dynamically.
