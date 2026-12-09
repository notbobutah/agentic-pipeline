#!/usr/bin/env bash
# Thin Jira Cloud REST v3 client for agent use.
# Credentials: AP_JIRA_SITE (https://<name>.atlassian.net), AP_JIRA_EMAIL,
# AP_JIRA_TOKEN (falls back to JIRA_API_KEY). Never echoes the token.
set -euo pipefail

SITE="${AP_JIRA_SITE:-${JIRA_SITE:-}}"
EMAIL="${AP_JIRA_EMAIL:-${JIRA_EMAIL:-}}"
TOKEN="${AP_JIRA_TOKEN:-${JIRA_API_KEY:-}}"

die() { echo "jira.sh: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "missing dependency: $1"; }
need curl; need jq

usage() {
  cat <<'EOF'
usage: jira.sh <command> [args]
  whoami                         current user (auth check)
  get <KEY>                      issue summary, status, type, assignee, description (ADF->text)
  search '<JQL>' [max]           search issues (default max 20)
  comments <KEY>                 list comments as text
  comment <KEY> '<text>'         add a plain-text comment (paragraphs split on blank lines)
  transitions <KEY>              list available transitions
  transition <KEY> '<name|id>'   move issue through a transition
  create <PROJECT> <Type> '<summary>' ['<description>']   create an issue, prints key
  assign <KEY> <accountId|me|none>
  link-pr <KEY> <url> ['<title>'] add a remote link (e.g. a GitHub PR) to the issue
  raw <METHOD> <path> [json]     escape hatch, e.g. raw GET /rest/api/3/project
EOF
}

api() { # method path [json-body]
  [[ -n "$SITE" ]] || die "set AP_JIRA_SITE (https://<name>.atlassian.net)"
  [[ -n "$EMAIL" && -n "$TOKEN" ]] || die "set AP_JIRA_EMAIL and AP_JIRA_TOKEN (Atlassian API token)"
  local args=(-sS --fail-with-body -u "$EMAIL:$TOKEN" -H 'Accept: application/json' -X "$1")
  [[ $# -ge 3 ]] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  curl "${args[@]}" "${SITE%/}$2"
}

# Plain text -> ADF document (one paragraph per blank-line-separated block).
adf() { jq -Rs '{type:"doc",version:1,content:(split("\n\n")|map(select(length>0))|map({type:"paragraph",content:[{type:"text",text:.}]}))}'; }

# ADF -> rough plain text, good enough for reading tickets.
ADF_TEXT='def t: if type=="object" then (if .type=="text" then .text elif .type=="hardBreak" then "\n" elif .type=="mention" then (.attrs.text//"@user") else ((.content//[])|map(t)|join("")) + (if (.type|IN("paragraph","heading","listItem","codeBlock","blockquote")) then "\n" else "" end) end) elif type=="array" then map(t)|join("") else "" end;'

cmd="${1:-}"; shift || true
case "$cmd" in
  whoami) api GET /rest/api/3/myself | jq '{accountId,displayName,emailAddress}' ;;
  get)
    [[ $# -eq 1 ]] || die "get <KEY>"
    api GET "/rest/api/3/issue/$1?fields=summary,status,issuetype,assignee,reporter,priority,labels,description,parent" |
      jq -r "$ADF_TEXT"'"\(.key) [\(.fields.issuetype.name)] \(.fields.summary)\nstatus: \(.fields.status.name)   assignee: \(.fields.assignee.displayName//"unassigned")   priority: \(.fields.priority.name//"-")\nlabels: \(.fields.labels|join(", "))\(if .fields.parent then "\nparent: \(.fields.parent.key)" else "" end)\n\n\(.fields.description|t)"' ;;
  search)
    [[ $# -ge 1 ]] || die "search '<JQL>' [max]"
    body=$(jq -n --arg jql "$1" --argjson max "${2:-20}" '{jql:$jql,maxResults:$max,fields:["summary","status","assignee","issuetype"]}')
    api POST /rest/api/3/search/jql "$body" |
      jq -r '.issues[]|"\(.key)\t\(.fields.status.name)\t\(.fields.issuetype.name)\t\(.fields.assignee.displayName//"-")\t\(.fields.summary)"' ;;
  comments)
    [[ $# -eq 1 ]] || die "comments <KEY>"
    api GET "/rest/api/3/issue/$1/comment?orderBy=created&maxResults=100" |
      jq -r "$ADF_TEXT"'.comments[]|"--- \(.author.displayName) @ \(.created)\n\(.body|t)"' ;;
  comment)
    [[ $# -eq 2 ]] || die "comment <KEY> '<text>'"
    body=$(printf '%s' "$2" | adf | jq '{body:.}')
    api POST "/rest/api/3/issue/$1/comment" "$body" | jq -r '"comment \(.id) added"' ;;
  transitions)
    [[ $# -eq 1 ]] || die "transitions <KEY>"
    api GET "/rest/api/3/issue/$1/transitions" | jq -r '.transitions[]|"\(.id)\t\(.name)\t-> \(.to.name)"' ;;
  transition)
    [[ $# -eq 2 ]] || die "transition <KEY> '<name|id>'"
    id=$(api GET "/rest/api/3/issue/$1/transitions" |
      jq -r --arg n "$2" '.transitions[]|select(.id==$n or (.name|ascii_downcase)==($n|ascii_downcase) or (.to.name|ascii_downcase)==($n|ascii_downcase))|.id' | head -1)
    [[ -n "$id" ]] || die "no transition '$2' on $1 (run: jira.sh transitions $1)"
    api POST "/rest/api/3/issue/$1/transitions" "$(jq -n --arg id "$id" '{transition:{id:$id}}')" >/dev/null
    echo "$1 transitioned via $id" ;;
  create)
    [[ $# -ge 3 ]] || die "create <PROJECT> <Type> '<summary>' ['<description>']"
    desc=$(printf '%s' "${4:-}" | adf)
    body=$(jq -n --arg p "$1" --arg t "$2" --arg s "$3" --argjson d "$desc" \
      '{fields:({project:{key:$p},issuetype:{name:$t},summary:$s} + (if ($d.content|length)>0 then {description:$d} else {} end))}')
    api POST /rest/api/3/issue "$body" | jq -r '.key' ;;
  assign)
    [[ $# -eq 2 ]] || die "assign <KEY> <accountId|me|none>"
    case "$2" in
      me) acct=$(api GET /rest/api/3/myself | jq -r .accountId); body=$(jq -n --arg a "$acct" '{accountId:$a}') ;;
      none) body='{"accountId":null}' ;;
      *) body=$(jq -n --arg a "$2" '{accountId:$a}') ;;
    esac
    api PUT "/rest/api/3/issue/$1/assignee" "$body" >/dev/null; echo "$1 assigned" ;;
  link-pr)
    [[ $# -ge 2 ]] || die "link-pr <KEY> <url> ['<title>']"
    body=$(jq -n --arg u "$2" --arg t "${3:-$2}" '{globalId:$u,object:{url:$u,title:$t,icon:{url16x16:"https://github.com/favicon.ico"}}}')
    api POST "/rest/api/3/issue/$1/remotelink" "$body" | jq -r '"remote link \(.id) added"' ;;
  raw)
    [[ $# -ge 2 ]] || die "raw <METHOD> <path> [json]"
    api "$@" ;;
  ""|-h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac
