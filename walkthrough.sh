#!/usr/bin/env bash
# One entry point for the POC: manage it, and walk through actor → AWS federation one command at a time.
#
#   ./walkthrough.sh [STEPS] [--yes [--all]] [--no-setup] [--list]   the walkthrough (the default)
#     STEPS       3 (only step 3), 3- (step 3 to the end), 2-4, or a list: 1,6. Default: all.
#                 "Before you start" (./walkthrough.sh up, then reset) runs first, unless --no-setup.
#     --list      print the steps and exit
#     --yes       don't stop at prompts: run the quick commands, skip the long ones (marked ⏱) and CloudShell's
#     --all       with --yes: run the long ones too
#     --no-setup  skip "Before you start"
#   At each prompt: Enter runs the command, s skips it, q quits. Ctrl-C stops only the running command.
#
#   ./walkthrough.sh status         what is deployed and running, and what is missing
#   ./walkthrough.sh up             create whatever is missing (calls scripts/00-60), then status
#   ./walkthrough.sh reset          back to the starting point: stop the proxies, delete the walkthrough's actors,
#                                   empty the bucket's actor/ prefix, remove the source IP lock, then status
#   ./walkthrough.sh down [kind|aws]   delete everything, or only the cluster or the AWS stacks (asks first)
#   ./walkthrough.sh proxy ACTOR... a local port to each actor, in the background until reset: s3-agent-1 → 18081,
#                                   s3-agent-2 → 18082, s3-agent-3 → 18083, intruder-1 → 18084 (aws-fed-other)
#   ./walkthrough.sh logs gateway|broker [MIN]   broker calls in the egress gateway's log or the broker's own log,
#                                   for the last MIN minutes (default 15), one line each
#   ./walkthrough.sh trail [MIN]    AssumeRoleWithWebIdentity in CloudTrail for the last MIN minutes (default 60)
#   ./walkthrough.sh check-doc      check that docs/walkthrough.md has every command, word for word, under its number
#
# Laptop commands run from this directory, exactly as shown. To paste them into your own shell (bash or zsh), first
# run: eval "$(scripts/env.sh)". Commands under "[in CloudShell]" are for AWS CloudShell; the script only shows them.
set -uo pipefail
cd "$(dirname "$0")"

TITLES=(
	"Before you start"
	"The trust: AWS trusts Substrate's actor JWT issuer"
	"Two actors from one template, each with an egress policy"
	"Each actor gets AWS credentials for its own identity"
	"Where the credentials came from"
	"Try to break it"
	"Credentials across suspend, resume, and expiry"
	"Lock the credentials to the egress address"
	"What AWS saw: the broker log and CloudTrail"
)
LAST=$((${#TITLES[@]} - 1))

if [ -t 1 ]; then B=$'\033[1m' D=$'\033[2m' Y=$'\033[33m' C=$'\033[36m' G=$'\033[32m' R=$'\033[31m' O=$'\033[0m'; else B= D= Y= C= G= R= O=; fi
W=$(($(tput cols 2>/dev/null || echo 110) - 8)); [ "$W" -gt 112 ] && W=112
die() { echo "$*" >&2; exit 1; }

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }
for a in "$@"; do
	case "$a" in
	-h | --help) usage; exit 0 ;;
	--list) for i in "${!TITLES[@]}"; do printf '  %s  %s\n' "$i" "${TITLES[$i]}"; done; exit 0 ;;
	esac
done

# ---- check-doc: list every walkthrough command (dump mode), and look for each in the doc --------------------------
DUMP=false
case "${1:-}" in
check-doc)
	"$0" __dump | python3 -I -c '
import base64, re, sys
doc = open("docs/walkthrough.md").read()
sections = {m[1]: m[2] for m in re.finditer(r"^### (\d+\.\d+) [^\n]*\n(.*?)(?=^#{2,3} |\Z)", doc, re.M | re.S)}
bad, seen = 0, set()
for line in sys.stdin:
    num, b64 = line.rstrip("\n").split("\t")
    cmd = base64.b64decode(b64).decode()
    seen.add(num)
    if num not in sections:
        print("✗ %s: no \"### %s\" heading in docs/walkthrough.md" % (num, num)); bad += 1
    elif cmd not in sections[num]:
        print("✗ %s: the command differs from the script\n%s" % (num, "\n".join("    " + l for l in cmd.splitlines()))); bad += 1
for num in sorted(set(sections) - seen, key=lambda n: [int(x) for x in n.split(".")]):
    print("✗ %s: in the doc, not in the script" % num); bad += 1
print("%d commands checked, %s" % (len(seen), "all match" if not bad else "%d problems" % bad))
sys.exit(1 if bad else 0)'
	exit ;;
__dump) DUMP=true ;;
esac

# ---- settings ---------------------------------------------------------------------------------------------------
# lib.sh: names and helpers (k, stack_output, actor_names). env.sh: the ate function and the values commands use.
source scripts/lib.sh
set +o errexit
export AWS_PAGER=
OTHER="${ATESPACE}-other"
load_env() { eval "$(scripts/env.sh)"; export -f ate; }
if ! $DUMP; then
	aws sts get-caller-identity >/dev/null 2>&1 || die "No AWS session (expired SSO?): run 'aws sso login', then try again."
	load_env
fi

# ================================================================================================ management
ok() { printf '  %s✓%s %-26s %s\n' "$G" "$O" "$1" "${2:-}"; }
no() { printf '  %s✗%s %-26s %s\n' "$R" "$O" "$1" "${2:-}"; }
info() { printf '  %s·%s %-26s %s\n' "$D" "$O" "$1" "${2:-}"; }
head1() { printf '\n%s%s%s\n' "$B" "$1" "$O"; }

cluster_up() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# idp_kids: the key ids ate-idp-server serves, over a port-forward.
idp_kids() {
	kubectl --context "$KUBE_CONTEXT" -n ate-system port-forward svc/idp 18445:443 >/dev/null 2>&1 &
	local pf=$! i
	for i in $(seq 1 20); do curl -sk -o /dev/null https://localhost:18445/healthz && break; sleep 0.5; done
	curl -sk https://localhost:18445/openid/v1/jwks | jq -r '[.keys[].kid] | sort | join(",")' 2>/dev/null
	kill "$pf" 2>/dev/null
}

source_lock() { # the CIDR the role is locked to, or nothing
	[ -n "${ROLE_NAME:-}" ] || return 0
	aws iam get-role-policy --role-name "$ROLE_NAME" --policy-name own-prefix \
		--query 'PolicyDocument.Statement[0].Condition.IpAddress."aws:SourceIp"' --output text 2>/dev/null | grep -v '^None$'
}

template_env() { # template_env NAME: one env value of the s3-agent template in $ATESPACE
	ate get actor-template s3-agent -a "$ATESPACE" -o json 2>/dev/null |
		jq -r --arg n "$1" '.. | objects | select(has("env")) | .env[] | select(.name == $n) | .value' | head -1
}

status() {
	NEED_TOOLS=false NEED_ISSUER=false NEED_KIND=false NEED_SUBSTRATE=false NEED_PUBLISH=false NEED_FED=false
	NEED_DEPLOY=false NEED_REPLACE=false
	local v host iss kid_pub kid_cluster n tag lock actors p up=false
	cluster_up && up=true

	head1 "AWS"
	ok "session" "account $(aws sts get-caller-identity --query Account --output text), $(aws sts get-caller-identity --query Arn --output text | sed 's|.*:assumed-role/||;s|/.*||'), $AWS_REGION"

	head1 "Tools (scripts/00-check-prereqs.sh)"
	if [ -x "$KUBECTL_ATE" ]; then ok "kubectl-ate" "$SUBSTRATE_VERSION, bin/kubectl-ate"; else no "kubectl-ate" "missing"; NEED_TOOLS=true; fi
	v=$("$KIND" version 2>/dev/null | awk '{print $2}')
	if [ "$v" = "$KIND_VERSION" ]; then ok "kind" "$v, bin/kind"; else no "kind" "${v:-missing}, want $KIND_VERSION"; NEED_TOOLS=true; fi

	head1 "Issuer (scripts/10-aws-issuer.sh, 40-publish-issuer.sh)"
	host=$(stack_output "$ISSUER_STACK" DistributionDomain 2>/dev/null | grep -v '^None$')
	if [ -n "$host" ]; then ok "issuer stack" "https://$host (S3 + CloudFront)"
	else no "issuer stack" "missing"; NEED_ISSUER=true NEED_SUBSTRATE=true NEED_PUBLISH=true NEED_FED=true; fi

	head1 "kind cluster (scripts/20-kind-up.sh, 30-install-substrate.sh)"
	if $up; then
		ok "cluster" "$CLUSTER_NAME, Kubernetes $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)"
		n=$(helm --kube-context "$KUBE_CONTEXT" list -A -o json 2>/dev/null |
			jq --arg v "${SUBSTRATE_VERSION#v}" '[.[] | select(.status == "deployed" and (.chart | endswith("-" + $v)))] | length')
		if [ "${n:-0}" -ge 4 ]; then ok "Substrate" "4 Helm releases, $SUBSTRATE_VERSION"
		else no "Substrate" "${n:-0} of 4 Helm releases deployed"; NEED_SUBSTRATE=true NEED_PUBLISH=true NEED_DEPLOY=true; fi
		iss=$(helm --kube-context "$KUBE_CONTEXT" get values substrate -n ate-system -o json 2>/dev/null | jq -r '.ateApi.actorJWTIssuer // empty')
		if [ -n "$host" ] && [ "$iss" = "https://$host" ]; then ok "actor JWT issuer" "$iss"
		else no "actor JWT issuer" "${iss:-unset}${host:+, want https://$host}"; NEED_SUBSTRATE=true NEED_PUBLISH=true; fi
		v=$(k -n ate-system get deploy -o json 2>/dev/null | jq -r '[.items[] | select((.status.readyReplicas // 0) < .spec.replicas) | .metadata.name] | join(" ")')
		if [ -z "$v" ]; then ok "ate-system deployments" "all ready"; else no "ate-system deployments" "not ready: $v"; fi
	else
		no "cluster" "no kind cluster $CLUSTER_NAME"; NEED_KIND=true NEED_SUBSTRATE=true NEED_PUBLISH=true NEED_DEPLOY=true
	fi
	if $up && [ -n "$host" ]; then
		kid_cluster=$(idp_kids)
		kid_pub=$(curl -fsS "https://$host/openid/v1/jwks" 2>/dev/null | jq -r '[.keys[].kid] | sort | join(",")' 2>/dev/null)
		if [ -n "$kid_cluster" ] && [ "$kid_cluster" = "$kid_pub" ]; then ok "published key set" "kid $kid_pub, same as the cluster's"
		else no "published key set" "CloudFront: ${kid_pub:-none}, cluster: ${kid_cluster:-unreachable}"; NEED_PUBLISH=true; fi
	fi

	head1 "AWS federation (scripts/50-aws-federation.sh)"
	if [ -n "$host" ] && [ "${OIDC_PROVIDER_ARN:-}" = "arn:aws:iam::$(aws sts get-caller-identity --query Account --output text):oidc-provider/$host" ]; then
		ok "federation stack" "OIDC provider, actor role, data bucket, broker"
		lock=$(source_lock)
		if [ -n "$lock" ]; then info "source IP lock" "$lock (reset removes it)"; else info "source IP lock" "none"; fi
	else
		no "federation stack" "${OIDC_PROVIDER_ARN:-missing}${host:+, want the OIDC provider for $host}"; NEED_FED=true NEED_DEPLOY=true NEED_REPLACE=true
	fi

	head1 "Demo (scripts/60-deploy-actor.sh)"
	if $up; then
		v=$(k -n "$ATESPACE" get workerpool s3-agent -o json 2>/dev/null | jq -r '"\(.status.readyReplicas // 0)/\(.spec.replicas)"')
		if [ -n "$v" ] && [ "${v%/*}" = "${v#*/}" ]; then ok "WorkerPool s3-agent" "$v workers ready"
		else no "WorkerPool s3-agent" "${v:-missing}"; NEED_DEPLOY=true; fi
		tag=$(ate get actor-template s3-agent -a "$ATESPACE" -o json 2>/dev/null | jq -r '.status.goldenSnapshotStatus.goldenTag.name // empty')
		if [ -z "$tag" ]; then no "ActorTemplate s3-agent" "missing, or no golden snapshot"; NEED_DEPLOY=true
		elif [ -n "${BROKER_URL:-}" ] && [ "$(template_env AWS_CONTAINER_CREDENTIALS_FULL_URI)" != "$BROKER_URL" ]; then
			no "ActorTemplate s3-agent" "points at another broker"; NEED_DEPLOY=true NEED_REPLACE=true
		else ok "ActorTemplate s3-agent" "golden snapshot $tag"; fi
		actors=$( { actor_names "$ATESPACE"; actor_names "$OTHER" | sed "s|^|$OTHER/|"; } | tr '\n' ' ')
		info "actors" "${actors:-none}${actors:+(reset deletes them)}"
		p=$(proxy_list | tr '\n' ' ')
		info "proxies" "${p:-none}"
	fi

	if $NEED_TOOLS || $NEED_ISSUER || $NEED_KIND || $NEED_SUBSTRATE || $NEED_PUBLISH || $NEED_FED || $NEED_DEPLOY; then
		printf '\n%sNot ready.%s ./walkthrough.sh up creates what is missing.\n' "$Y" "$O"
		return 1
	fi
	printf '\n%sReady.%s\n' "$G" "$O"
}

up() {
	status && return 0
	echo
	set -e
	$NEED_TOOLS && { head1 "scripts/00-check-prereqs.sh"; scripts/00-check-prereqs.sh; }
	$NEED_ISSUER && { head1 "scripts/10-aws-issuer.sh (CloudFront takes several minutes)"; scripts/10-aws-issuer.sh; }
	$NEED_KIND && { head1 "scripts/20-kind-up.sh"; scripts/20-kind-up.sh; }
	$NEED_SUBSTRATE && { head1 "scripts/30-install-substrate.sh"; scripts/30-install-substrate.sh; }
	$NEED_PUBLISH && { head1 "scripts/40-publish-issuer.sh"; scripts/40-publish-issuer.sh; }
	$NEED_FED && { head1 "scripts/50-aws-federation.sh"; scripts/50-aws-federation.sh; }
	if $NEED_DEPLOY; then
		head1 "scripts/60-deploy-actor.sh"
		if $NEED_REPLACE; then REPLACE=1 scripts/60-deploy-actor.sh; else scripts/60-deploy-actor.sh; fi
	fi
	set +e
	load_env
	status
}

reset() {
	local space a lock
	head1 "Stop the proxies"
	proxy_stop
	head1 "Delete the walkthrough's actors"
	for space in "$ATESPACE" "$OTHER"; do
		for a in $(actor_names "$space"); do ate delete actor "$a" -a "$space"; done
	done
	if ate get atespace "$OTHER" >/dev/null 2>&1; then
		ate delete actor-template s3-agent -a "$OTHER" 2>/dev/null
		ate delete atespace "$OTHER"
	fi
	if [ -n "${BUCKET:-}" ]; then
		head1 "Empty s3://$BUCKET/actor/"
		aws s3 rm "s3://$BUCKET/actor/" --recursive | sed 's/^/  /'
	fi
	head1 "Remove the source IP lock"
	lock=$(source_lock)
	if [ -n "$lock" ]; then
		echo "  locked to $lock; redeploying without it (about a minute)"
		ALLOWED_SOURCE_CIDR="" scripts/50-aws-federation.sh >/dev/null && echo "  removed"
	else
		echo "  none"
	fi
	status
}

down() {
	local what=${1:-all} r
	case "$what" in
	all) echo "This deletes the kind cluster $CLUSTER_NAME and both AWS stacks ($ISSUER_STACK, $FEDERATION_STACK)." ;;
	kind) echo "This deletes the kind cluster $CLUSTER_NAME." ;;
	aws) echo "This deletes both AWS stacks ($ISSUER_STACK, $FEDERATION_STACK) and their buckets' contents." ;;
	*) die "down: say all, kind, or aws" ;;
	esac
	read -r -p "Type yes to go on: " r </dev/tty
	[ "$r" = yes ] || die "Nothing deleted."
	proxy_stop
	exec scripts/90-teardown.sh "$what"
}

# ---- proxies: kubectl ate proxy actor, in the background, one per actor ------------------------------------------
port_of() { case "$1" in s3-agent-1) echo 18081 ;; s3-agent-2) echo 18082 ;; s3-agent-3) echo 18083 ;; intruder-1) echo 18084 ;; *) return 1 ;; esac; }
space_of() { case "$1" in intruder-*) echo "$OTHER" ;; *) echo "$ATESPACE" ;; esac; }

proxy_list() {
	local f
	for f in "$STATE_DIR"/proxy-*.pid; do
		[ -e "$f" ] || continue
		kill -0 "$(cat "$f")" 2>/dev/null && basename "$f" .pid | sed 's/^proxy-//' | while read -r a; do echo "$a:$(port_of "$a")"; done
	done
}

proxy_stop() {
	local f
	for f in "$STATE_DIR"/proxy-*.pid; do
		[ -e "$f" ] || continue
		kill "$(cat "$f")" 2>/dev/null && echo "  stopped $(basename "$f" .pid | sed 's/^proxy-//')"
		rm -f "$f"
	done
	return 0
}

proxy() { # proxy ACTOR...
	local a port space pidf i
	[ $# -gt 0 ] || die "proxy: name the actors (s3-agent-1, s3-agent-2, s3-agent-3, intruder-1)"
	for a in "$@"; do
		port=$(port_of "$a") || die "proxy: no port for $a"
		space=$(space_of "$a")
		pidf="$STATE_DIR/proxy-$a.pid"
		if [ -e "$pidf" ] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
			echo "127.0.0.1:$port → $space/$a (already running)"; continue
		fi
		# Not the ate function: $! must be kubectl-ate itself, so reset can stop it.
		nohup "$KUBECTL_ATE" --context "$KUBE_CONTEXT" proxy actor "$a" "$port:8080" -a "$space" \
			>"$STATE_DIR/proxy-$a.log" 2>&1 &
		echo $! >"$pidf"
		for i in $(seq 1 60); do
			curl -fsS -o /dev/null "http://127.0.0.1:$port/readyz" 2>/dev/null && break
			kill -0 "$(cat "$pidf")" 2>/dev/null || break
			sleep 1
		done
		if curl -fsS -o /dev/null "http://127.0.0.1:$port/readyz" 2>/dev/null; then
			echo "127.0.0.1:$port → $space/$a (log: .state/proxy-$a.log)"
		else
			echo "127.0.0.1:$port → $space/$a: not answering; see .state/proxy-$a.log" >&2
			tail -3 "$STATE_DIR/proxy-$a.log" >&2
			return 1
		fi
	done
}

# ---- logs and trail -----------------------------------------------------------------------------------------------
logs() { # logs gateway|broker [MIN]
	local min=${2:-15}
	case "${1:-}" in
	gateway)
		k -n ate-system logs deploy/atenet-egress --since "${min}m" 2>/dev/null | grep -F "http.host=$BROKER_HOST" |
			perl -ne 'my ($ts) = /^(\S+)/; my %f = /(http\.status|ate\.atespace|ate\.actor\.name|ate\.actor\.uid)=(\S+)/g;
				printf "%s  %s  %s/%s  uid=%s\n", substr($ts, 0, 19), $f{"http.status"}, $f{"ate.atespace"}, $f{"ate.actor.name"}, $f{"ate.actor.uid"}' |
			grep . || echo "no broker requests in the last $min minutes"
		;;
	broker)
		aws logs tail "/aws/lambda/$BROKER_FN" --since "${min}m" --format short 2>/dev/null | python3 -I -c '
import json, sys
n = 0
for line in sys.stdin:
    ts, _, rest = line.partition(" ")
    try:
        e = json.loads(rest)
    except ValueError:
        continue
    n += 1
    if e.get("event") == "issued":
        print("%s  issued  %-32s uid=%s  expires %s" % (ts, e["sub"], e.get("actorUID"), e["expiration"]))
    else:
        print("%s  denied  %-32s %s: %s" % (ts, e.get("sub"), e.get("code"), e.get("message")))
if not n:
    print("no broker events yet (CloudWatch Logs can be 10 seconds behind)")'
		;;
	*) die "logs: say which log: gateway or broker" ;;
	esac
}

trail() { # trail [MIN]
	local since
	since=$(python3 -I -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(minutes=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "${1:-60}")
	aws cloudtrail lookup-events --start-time "$since" \
		--lookup-attributes AttributeKey=EventName,AttributeValue=AssumeRoleWithWebIdentity \
		--query 'Events[].CloudTrailEvent' --output json |
		python3 -I -c '
import json, sys
host = sys.argv[1]
events = [json.loads(e) for e in json.load(sys.stdin)]
events = [e for e in events if host in json.dumps(e.get("userIdentity", {})) or host in json.dumps(e.get("responseElements") or {})]
if not events:
    print("none yet (CloudTrail is 5-15 minutes behind)")
for e in sorted(events, key=lambda e: e["eventTime"]):
    u = e.get("userIdentity", {})
    creds = (e.get("responseElements") or {}).get("credentials") or {}
    print("%s  %-21s user=%-32s session=%-20s akid=%-20s from=%s" % (e["eventTime"], e.get("errorCode") or "ok",
          u.get("userName", "-"), (e.get("requestParameters") or {}).get("roleSessionName", "-"),
          creds.get("accessKeyId", "-"), e.get("sourceIPAddress")))' "${ISSUER#https://}"
}

case "${1:-}" in
status) status; exit ;;
up) up; exit ;;
reset) reset; exit ;;
down) shift; down "$@" ;;
proxy) shift; proxy "$@"; exit ;;
logs) shift; logs "$@"; exit ;;
trail) shift; trail "$@"; exit ;;
esac

# ================================================================================================ walkthrough
YES=false ALL=false SETUP=true SPEC=""
$DUMP && { set -- --yes --all --no-setup; }
for a in "$@"; do
	case "$a" in
	--yes | -y) YES=true ;;
	--all) ALL=true ;;
	--no-setup) SETUP=false ;;
	[0-9]*) SPEC=$a ;;
	*) die "unknown argument $a (see --help)" ;;
	esac
done
SEL=()
IFS=, read -r -a parts <<<"${SPEC:-1-}"
for part in "${parts[@]}"; do
	case "$part" in
	*-*) lo=${part%-*}; hi=${part#*-}; hi=${hi:-$LAST}; for ((i = lo; i <= hi; i++)); do SEL[$i]=1; done ;;
	*) SEL[$part]=1 ;;
	esac
done
want() { [ -n "${SEL[$1]:-}" ]; }
trap 'printf "\n"' INT # Ctrl-C stops the command that's running, not the walkthrough
SKIPPED=()
wrap() { fold -s -w "$W" | sed "s/^/${1:-}/"; }

finish() {
	$DUMP && return 0
	printf '\n%s━━ When you are done%s\n' "$B" "$O"
	echo "  ./walkthrough.sh reset      stop the proxies, delete the actors, remove the source IP lock (the starting point for another run)"
	echo "  ./walkthrough.sh down       delete the cluster and both AWS stacks (down kind, down aws: one side)"
	if [ ${#SKIPPED[@]} -gt 0 ]; then
		echo "  Skipped this run:"
		printf '    %s\n' "${SKIPPED[@]}"
	fi
}

ask() { # Enter = run (0), s = skip (1), q = quit
	$YES && return 0
	local r
	read -r -p "$1" r </dev/tty || r=q
	case "$r" in q | Q) finish; exit 0 ;; s | S | n | N) return 1 ;; *) return 0 ;; esac
}

# cmd VAR <<'EOF' … EOF: a command as you'd type it, into VAR
cmd() { IFS= read -r -d '' "$1"; printf -v "$1" '%s' "${!1%$'\n'}"; }

# run TITLE CMD [LOOK] [LONG] [WHERE]
#   TITLE  what this command shows, in a few words
#   CMD    the command, as you'd type it
#   LOOK   what to look for in the output (one line per line)
#   LONG   "≈2 min, …": a long command; --yes skips it unless --all
#   WHERE  empty: runs on the laptop, from this directory. cloudshell: shown only, for you to paste into AWS CloudShell.
N=0
run() {
	local title=$1 cmd=$2 look=${3:-} long=${4:-} where=${5:-} rc
	N=$((N + 1))
	$DUMP && { printf '%s.%s\t%s\n' "$CUR" "$N" "$(printf '%s' "$cmd" | base64 | tr -d '\n')"; return 0; }
	printf '\n %s%s.%s  %s%s%s\n' "$B" "$CUR" "$N" "$title" "${long:+  ${Y}⏱ $long}" "$O"
	[ "$where" = cloudshell ] && printf '      %s[in CloudShell]%s\n' "$Y" "$O"
	sed "s/^/      ${C}\$ /;2,\$s/\\\$ /  /;s/\$/${O}/" <<<"$cmd"
	[ -n "$look" ] && sed "1s/^/      ${D}look for: /;2,\$s/^/      ${D}          /;s/\$/${O}/" <<<"$look"
	if [ "$where" = cloudshell ]; then
		if $YES; then echo "      ${Y}skipped (CloudShell)${O}"; SKIPPED+=("$CUR.$N $title"); return 1; fi
		ask "      paste it into CloudShell, then [Enter] · q quit "
		return 0
	fi
	if [ -n "$long" ] && $YES && ! $ALL; then echo "      ${Y}skipped (--all runs it)${O}"; SKIPPED+=("$CUR.$N $title"); return 1; fi
	ask "      [Enter] run · s skip · q quit " || { SKIPPED+=("$CUR.$N $title"); return 1; }
	echo
	bash -c "$cmd"
	rc=$?
	[ $rc -ne 0 ] && [ $rc -ne 130 ] && echo "      ${Y}(exit $rc)${O}"
	return 0
}

step() {
	CUR=$1 N=0
	$DUMP && return 0
	local t="Step $1: ${TITLES[$1]}"
	[ "$1" = 0 ] && t=${TITLES[0]}
	printf '\n\n%s━━ %s %s%s\n' "$B" "$t" "$(printf '━%.0s' $(seq 1 $((W - ${#t}))))" "$O"
	echo "$2" | wrap " "
	local ref="Step $1"; [ "$1" = 0 ] && ref="Before you start"
	printf ' %sMore: docs/walkthrough.md → "%s"%s\n' "$D" "$ref" "$O"
}
console() { # console "Where|What" lines: where to look in the AWS console
	$DUMP && return 0
	printf '\n %s── In the AWS console%s (%s)\n' "$B" "$O" "$AWS_REGION"
	while IFS='|' read -r where what; do
		[ -z "$where" ] && continue
		printf '      %s%s%s\n' "$C" "$where" "$O"
		echo "$what" | wrap "        "
	done <<<"$1"
	$YES && return 0
	local r; read -r -p "      [Enter] next step · q quit " r </dev/tty; [ "${r:-}" = q ] && { finish; exit 0; }
	return 0
}

# ================================================================================================ Before you start
if $SETUP; then
	step 0 "Check that everything is deployed, and create what isn't. Then go back to the starting point: no actors, no proxies, no source IP lock. With everything up, this takes about 30 seconds."
	run "Check, and fix what is missing" "./walkthrough.sh up" "✓ on every line, then Ready.
(from nothing, up runs scripts/00 … 60: about 20 minutes, most of it CloudFront)"
	run "Back to the starting point" "./walkthrough.sh reset" "actors: none · proxies: none · source IP lock: none"
	$DUMP || load_env
fi

# ================================================================================================ Step 1
if want 1; then
	step 1 "AWS trusts one thing about the cluster: the issuer of its actor JWTs. ate-idp-server publishes the issuer's discovery document and key set; a CloudFront copy makes them public. An IAM OIDC provider names that issuer, and one IAM role trusts it for any actor in atespace aws-fed. Nothing in AWS can reach the cluster."
	run "The issuer's discovery document, from CloudFront" \
		"curl -s \"\$ISSUER/.well-known/openid-configuration\" | jq '{issuer, jwks_uri, id_token_signing_alg_values_supported}'" \
		"issuer: https://<distribution>.cloudfront.net, the value of ateApi.actorJWTIssuer in the install
RS256: the key scripts/30 created before the install"
	cmd X <<'EOF'
echo "CloudFront: $(curl -s "$ISSUER/openid/v1/jwks" | jq -r '.keys[] | "\(.kid) \(.alg)"')"
kubectl --context kind-aws-fed -n ate-system port-forward svc/idp 18444:443 >/dev/null & sleep 2
echo "cluster:    $(curl -sk https://localhost:18444/openid/v1/jwks | jq -r '.keys[] | "\(.kid) \(.alg)"')"; kill $!
EOF
	run "The key AWS sees, and the key the cluster signs with" "$X" \
		"the same kid on both lines. After a key rotation or a new cluster they differ until scripts/40 publishes again."
	run "The IAM OIDC provider for that issuer" \
		"aws iam get-open-id-connect-provider --open-id-connect-provider-arn \"\$OIDC_PROVIDER_ARN\" --query '{url:Url,audiences:ClientIDList}'" \
		"url: the CloudFront host · audiences: sts.amazonaws.com, the aud the egress gateway puts in actor JWTs"
	run "Who may assume the actor role" \
		"aws iam get-role --role-name \"\$ROLE_NAME\" --query 'Role.AssumeRolePolicyDocument.Statement[0].{principal:Principal.Federated,action:Action,condition:Condition}'" \
		"sts:AssumeRoleWithWebIdentity, only through that provider
<host>:aud = sts.amazonaws.com · <host>:sub like actor/aws-fed/*: any actor in atespace aws-fed, no other"
	run "What the role allows: one prefix per actor" \
		"aws iam get-role-policy --role-name \"\$ROLE_NAME\" --policy-name own-prefix --query 'PolicyDocument.Statement[].{sid:Sid,action:Action,resource:Resource,condition:Condition}'" \
		"…/\${<host>:sub}/*: AWS fills in the JWT's sub, so every actor shares the role and each reaches only actor/aws-fed/<its name>/
no IpAddress condition yet (step 7 adds it)"
	console "IAM → Identity providers → <host>.cloudfront.net|The audience sts.amazonaws.com
IAM → Roles → substrate-aws-fed-federation-ActorRole-…|Trust relationships (the sub condition) and Permissions (own-prefix)"
fi

# ================================================================================================ Step 2
if want 2; then
	step 2 "Both actors come from the s3-agent template: the same image (Python and boto3, no credential code) and the same environment. Each actor gets its own egress policy. Its https rule makes the egress gateway terminate TLS for the broker and put an actor JWT in Authorization; its tlsPassthrough rule lets S3 and STS traffic through untouched, because the SDK signs those requests itself."
	run "What the template tells the AWS SDK" \
		"ate get actor-template s3-agent -a aws-fed -o json | jq -c '.. | objects | select(has(\"env\")) | .env[]'" \
		"AWS_CONTAINER_CREDENTIALS_FULL_URI: the broker's URL · AWS_CONTAINER_AUTHORIZATION_TOKEN: placeholder
the SDK's default credential chain calls that URL with that header; the actor has no credential of its own"
	cmd X <<'EOF'
ate create actor s3-agent-1 -a aws-fed --template s3-agent
ate create actor s3-agent-2 -a aws-fed --template s3-agent
EOF
	run "Create two actors from it" "$X" \
		"ACTOR_STATE_SUSPENDED, no worker pod: created, not started
(already exists: run ./walkthrough.sh reset first)"
	cmd X <<'EOF'
sed -e "s|__BROKER_HOST__|$BROKER_HOST|" -e "s|__AWS_REGION__|$AWS_REGION|g" manifests/egress-policy.yaml.tmpl > .state/egress-policy.yaml
grep -v '^#' .state/egress-policy.yaml
EOF
	run "The egress policy each actor gets" "$X" \
		"https: the broker's host · replaceHeaders: Authorization ← actorJwt, audience sts.amazonaws.com, 15 minutes
tlsPassthrough: S3 and STS in $AWS_REGION, port 443. Any other name is refused, at DNS."
	cmd X <<'EOF'
ate create egress-policy s3-agent-1 -a aws-fed -f .state/egress-policy.yaml
ate create egress-policy s3-agent-2 -a aws-fed -f .state/egress-policy.yaml
EOF
	run "Give each actor that policy" "$X" "RULES 2 for each actor"
	run "Open a local port to each actor" "./walkthrough.sh proxy s3-agent-1 s3-agent-2" \
		"127.0.0.1:18081 → aws-fed/s3-agent-1 · 127.0.0.1:18082 → aws-fed/s3-agent-2
kubectl ate proxy actor, in the background until reset. The first request resumes the actor."
	run "Both actors are running now" "ate get actors -a aws-fed" \
		"ACTOR_STATE_RUNNING, each on an s3-agent worker pod"
fi

# ================================================================================================ Step 3
if want 3; then
	step 3 "Each actor calls STS and S3 with the AWS SDK. The SDK fetched credentials from the broker through the egress gateway, which put that actor's JWT on the request. The broker exchanged the JWT with STS (AssumeRoleWithWebIdentity). Same role for both actors; the JWT's sub makes the difference."
	cmd X <<'EOF'
curl -s localhost:18081/whoami | jq -r .Arn
curl -s localhost:18082/whoami | jq -r .Arn
EOF
	run "Each actor asks STS who it is" "$X" \
		"…:assumed-role/substrate-aws-fed-federation-ActorRole-…/aws-fed.s3-agent-1, and …/aws-fed.s3-agent-2
the session name comes from the JWT's sub, which the gateway set from the connection, not from the actor"
	cmd X <<'EOF'
curl -s -X POST localhost:18081/put -d '{"key":"actor/aws-fed/s3-agent-1/notes.txt","body":"written by s3-agent-1"}' | jq -c
curl -s -X POST localhost:18082/put -d '{"key":"actor/aws-fed/s3-agent-2/notes.txt","body":"written by s3-agent-2"}' | jq -c
curl -s -X POST localhost:18081/list -d '{"prefix":"actor/aws-fed/s3-agent-1/"}' | jq -c
EOF
	run "Each actor writes under its own prefix" "$X" \
		"{\"put\": \"s3://…/actor/aws-fed/s3-agent-1/notes.txt\"}, the same for s3-agent-2
{\"keys\": [\"actor/aws-fed/s3-agent-1/notes.txt\"]}"
	cmd X <<'EOF'
curl -s -X POST localhost:18082/get -d '{"key":"actor/aws-fed/s3-agent-1/notes.txt"}' | jq -r .error
curl -s -X POST localhost:18082/put -d '{"key":"actor/aws-fed/s3-agent-1/notes.txt","body":"overwritten"}' | jq -r .error
curl -s -X POST localhost:18082/list -d '{"prefix":"actor/aws-fed/s3-agent-1/"}' | jq -r .message
EOF
	run "s3-agent-2 reaches for s3-agent-1's prefix" "$X" \
		"AccessDenied, AccessDenied, then: …/aws-fed.s3-agent-2 is not authorized to perform: s3:ListBucket … because no identity-based policy allows it
same role, different sub: \${<host>:sub} resolves to s3-agent-2's prefix"
fi

# ================================================================================================ Step 4
if want 4; then
	step 4 "The SDK holds temporary AWS credentials in the actor's memory. It never held the JWT: the egress gateway added it on the way out. Three records show the exchange: the gateway's log, the broker's log, and CloudTrail (step 8)."
	run "What the SDK holds" "curl -s localhost:18081/creds | jq" \
		"method: container-role (AWS_CONTAINER_CREDENTIALS_FULL_URI) · accessKeyId: ASIA…, a role session · expiration: an hour from the first call"
	run "The egress gateway's log: broker requests, by actor" "./walkthrough.sh logs gateway 15" \
		"200  aws-fed/s3-agent-1  uid=…, and the same for s3-agent-2: the gateway terminated TLS for the broker, so it logs the HTTP request and the actor it came from
S3 and STS calls aren't here: they pass through without HTTP details"
	run "The broker's log: one exchange per actor" "./walkthrough.sh logs broker 15" \
		"issued  actor/aws-fed/s3-agent-1  uid=<the same uid>  expires …, and one for s3-agent-2
one each: the SDK reuses the credentials until 15 minutes before they expire"
	run "The broker's code: no credentials of its own" "sed -n '/^def handler/,\$p' broker/app.py" \
		"the JWT from Authorization goes to sts.assume_role_with_web_identity as is; STS verifies it, not the broker
the broker's own role only writes logs"
	console "CloudWatch → Log groups → /aws/lambda/substrate-aws-fed-federation-Broker-…|The issued and denied events above
Lambda → Functions → substrate-aws-fed-federation-Broker-…|Configuration → Function URL: auth type NONE"
fi

# ================================================================================================ Step 5
if want 5; then
	step 5 "The broker URL is public, so it can't be what keeps credentials safe. Three things do: the issuer's key (only the egress gateway can mint a JWT that verifies), the egress policy (no rule, no route to the broker), and the role's trust policy (only atespace aws-fed). Try each."
	cmd X <<'EOF'
curl -s "$BROKER_URL" | jq -c
curl -s -H 'Authorization: eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJhY3Rvci9hd3MtZmVkL3MzLWFnZW50LTEiLCJhdWQiOiJzdHMuYW1hem9uYXdzLmNvbSJ9.bm90LWEtc2lnbmF0dXJl' "$BROKER_URL" | jq -c
EOF
	run "Call the broker yourself: no JWT, then a forged one" "$X" \
		"{\"message\":\"Authorization does not hold a JWT\"}
{\"code\":\"InvalidIdentityToken\",…}: the token claims sub=actor/aws-fed/s3-agent-1 but no key signed it; STS refuses"
	cmd X <<'EOF'
ate create actor s3-agent-3 -a aws-fed --template s3-agent
./walkthrough.sh proxy s3-agent-3
curl -s localhost:18083/whoami | jq -r .message
EOF
	run "An actor with no egress policy" "$X" \
		"Could not connect to the endpoint URL: \"https://<broker>/\": the DNS filter refused the broker's name. The broker never hears from it."
	run "The same template in a second atespace, aws-fed-other" "ATESPACE=aws-fed-other scripts/60-deploy-actor.sh" \
		"Creating atespace aws-fed-other … the golden snapshot's tag (about a minute)"
	cmd X <<'EOF'
ate create actor intruder-1 -a aws-fed-other --template s3-agent
ate create egress-policy intruder-1 -a aws-fed-other -f .state/egress-policy.yaml
./walkthrough.sh proxy intruder-1
curl -s localhost:18084/whoami | jq -r .message
EOF
	run "An actor there, with the same egress policy" "$X" \
		"Received non 200 response 403 … AccessDenied … Not authorized to perform sts:AssumeRoleWithWebIdentity
its JWT is valid, but its sub is actor/aws-fed-other/intruder-1, and the trust policy wants actor/aws-fed/*"
	cmd X <<'EOF'
sleep 10
./walkthrough.sh logs broker 5
EOF
	run "What the broker saw" "$X" \
		"denied  actor/aws-fed/s3-agent-1  InvalidIdentityToken: the forged token (the broker logs the sub it claims; it doesn't verify)
denied  actor/aws-fed-other/intruder-1  AccessDenied, three times: the SDK retries
nothing from s3-agent-3"
	run "The gateway's view: the 403s, by actor" "./walkthrough.sh logs gateway 5" \
		"403  aws-fed-other/intruder-1, three times. No line for s3-agent-3: it never got a connection out."
fi

# ================================================================================================ Step 6
if want 6; then
	step 6 "The credentials live in the actor's process memory, so a memory snapshot keeps them: a resumed actor carries on with the same key, without asking the broker. When they near expiry, the SDK asks again, and the gateway mints a fresh JWT for that request."
	cmd X <<'EOF'
curl -s localhost:18081/creds | jq -r .accessKeyId
ate suspend actor s3-agent-1 -a aws-fed --mode sync
EOF
	run "Note the key, then suspend s3-agent-1" "$X" \
		"ASIA…, then ACTOR_STATE_SUSPENDED with no worker pod: a full memory snapshot, in object storage (--mode sync)"
	cmd X <<'EOF'
curl -s localhost:18081/creds | jq -r .accessKeyId
ate get actor s3-agent-1 -a aws-fed
EOF
	run "Ask again: the request resumes it" "$X" \
		"the same ASIA… key · ACTOR_STATE_RUNNING again (ate resume actor does the same without a request)"
	run "No new exchange with STS" "./walkthrough.sh logs broker 10" \
		"no issued event for s3-agent-1 after the suspend: the snapshot brought the credentials back. It holds no JWT."
	cmd X <<'EOF'
key=$(curl -s localhost:18081/creds | jq -r .accessKeyId)
echo "$(date +%T) $key expires $(curl -s localhost:18081/creds | jq -r .expiration)"
while [ "$(curl -s localhost:18081/creds | jq -r .accessKeyId)" = "$key" ]; do sleep 60; done
echo "$(date +%T) refreshed:"; curl -s localhost:18081/creds | jq -c
./walkthrough.sh logs broker 5
EOF
	run "Wait for the SDK to refresh them" "$X" \
		"after about 45 minutes (15 before expiry): a new ASIA… key, an hour later expiration, and one new issued event for s3-agent-1
the same happens when an actor resumes after its credentials have run out" "up to 45 min"
fi

# ================================================================================================ Step 7
if want 7; then
	step 7 "Credentials that leave the actor work anywhere until they expire. The role can require that S3 requests come from the egress address, with aws:SourceIp. On kind, that's your laptop's public address. To try the credentials from somewhere else, open AWS CloudShell in $AWS_REGION: it has its own address."
	cmd X <<'EOF'
curl -s 'localhost:18081/creds?reveal=true' | jq -r '"export AWS_ACCESS_KEY_ID=\(.accessKeyId) AWS_SECRET_ACCESS_KEY=\(.secretAccessKey) AWS_SESSION_TOKEN=\(.sessionToken)"'
echo "export BUCKET=$BUCKET"
EOF
	run "Copy s3-agent-1's credentials, as if they leaked" "$X" \
		"two export lines: paste both into CloudShell"
	cmd X <<'EOF'
curl -s https://checkip.amazonaws.com
aws sts get-caller-identity --query Arn --output text
aws s3 ls "s3://$BUCKET/actor/aws-fed/s3-agent-1/"
EOF
	run "Use them from CloudShell" "$X" \
		"an AWS address, not yours · …/aws-fed.s3-agent-1 · notes.txt: the leaked credentials work there" "" cloudshell
	run "Lock the role to your public address" \
		"ALLOWED_SOURCE_CIDR=\"\$(curl -s https://checkip.amazonaws.com)/32\" scripts/50-aws-federation.sh" \
		"source <your address>/32, then Successfully created/updated stack" "≈1 min"
	run "The condition, on both statements" \
		"aws iam get-role-policy --role-name \"\$ROLE_NAME\" --policy-name own-prefix --query 'PolicyDocument.Statement[].Condition'" \
		"IpAddress aws:SourceIp <your address>/32 on the object statement and the list statement"
	run "Try again from CloudShell" "$X" \
		"AccessDenied … not authorized to perform: s3:ListBucket, with the same credentials
get-caller-identity still answers: it needs no permissions, so IAM can't deny it" "" cloudshell
	cmd X <<'EOF'
curl -s localhost:18081/creds | jq -r .accessKeyId
curl -s -X POST localhost:18081/list -d '{"prefix":"actor/aws-fed/s3-agent-1/"}' | jq -c
curl -s -X POST localhost:18081/put -d '{"key":"actor/aws-fed/s3-agent-1/locked.txt","body":"after the lock"}' | jq -c
EOF
	run "The actor still works, with the same key" "$X" \
		"the key from 7.1 · the listing · the put succeeds: its S3 traffic leaves through the egress gateway, from the allowed address
the condition is checked on every request, so the credentials didn't have to change"
	run "Remove the lock" "scripts/50-aws-federation.sh" \
		"source any. (On kind, everything behind your router shares the allowed address, and a new network breaks the actors' S3 calls.)" "≈1 min"
	console "CloudShell|$AWS_REGION, the terminal icon in the console's top bar. When done: unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN (the copied credentials stay valid until they expire)
IAM → Roles → substrate-aws-fed-federation-ActorRole-… → own-prefix|The IpAddress condition while the lock is on"
fi

# ================================================================================================ Step 8
if want 8; then
	step 8 "The broker logs each exchange with the JWT's sub and the actor's UID. CloudTrail is AWS's own record of each AssumeRoleWithWebIdentity: the subject, the OIDC provider, the session, and the key it issued. It is 5–15 minutes behind."
	run "The broker, last hour" "./walkthrough.sh logs broker 60" \
		"issued for s3-agent-1 and s3-agent-2 · denied for the forged token and intruder-1 · a second issued for s3-agent-1 if 6.4 ran"
	run "AssumeRoleWithWebIdentity in CloudTrail, last hour" "./walkthrough.sh trail 60" \
		"ok  user=actor/aws-fed/s3-agent-1  session=aws-fed.s3-agent-1  akid=ASIA…: akid is the key 6.1 showed
AccessDenied  user=actor/aws-fed-other/intruder-1: the trust policy's refusals (the forged token has no event at all)
from=: the broker's address (Lambda), not the cluster's"
	console "CloudTrail → Event history|Lookup attribute Event name = AssumeRoleWithWebIdentity; open an event: userIdentity (userName = the actor's sub), responseElements.subjectFromWebIdentityToken"
fi

finish
