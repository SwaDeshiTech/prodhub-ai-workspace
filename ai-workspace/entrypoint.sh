#!/bin/sh
set -u

mkdir -p /workspace

# Managed mode receives a workspace-bound gateway token, never provider credentials.
configure_managed_gateway() {
  gateway_config_dir="${XDG_CONFIG_HOME:-/workspace/.config}/opencode"
  mkdir -p "$gateway_config_dir"
  python - "$gateway_config_dir/opencode.json" <<'PYGATEWAY'
import json, os, sys, urllib.request, urllib.parse
path = sys.argv[1]
try:
    with open(path) as f: config = json.load(f)
except (OSError, ValueError):
    config = {}
config.update({"$schema":"https://opencode.ai/config.json", "enabled_providers":["prodhub"],
               "share":"disabled", "autoupdate":False, "model":"prodhub/unavailable", "small_model":"prodhub/unavailable"})
config.pop("update",None)
config["provider"]={"prodhub":{"npm":"@ai-sdk/openai-compatible","name":"ProdHub AI Gateway",
                    "options":{"baseURL":"http://prodhub-ai-gateway.prodhub-ai-gateway.svc.cluster.local:8080/v1",
                               "apiKey":"{env:AI_GATEWAY_TOKEN}"},"models":{}}}
config.setdefault("permission",{})["websearch"]="deny"
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl): return None
ready = False
try:
    base = os.environ.get("AI_GATEWAY_BASE_URL", "").rstrip("/")
    url = urllib.parse.urlsplit(base)
    internal = url.hostname == "prodhub-ai-gateway.prodhub-ai-gateway.svc.cluster.local" and url.port == 8080
    loopback = url.hostname in ("127.0.0.1", "::1")
    if url.username or url.password or url.query or url.fragment or url.path != "/v1" or not url.hostname:
        raise ValueError("invalid endpoint")
    if url.scheme != "https" and not (url.scheme == "http" and (internal or loopback)):
        raise ValueError("invalid transport")
    token = os.environ.get("AI_GATEWAY_TOKEN", "")
    if not 32 <= len(token) <= 4096 or "\n" in token or "\r" in token: raise ValueError("missing identity")
    request = urllib.request.Request(base+"/models", headers={"Authorization":"Bearer "+token})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(request, timeout=5) as response:
        raw = response.read(65537)
    if len(raw)>65536: raise ValueError("oversized catalog")
    rows=json.loads(raw)["data"]
    if not isinstance(rows,list) or not 1 <= len(rows) <= 64: raise ValueError("no approved models")
    models={}
    for row in rows:
        alias=row["id"]
        if not isinstance(alias,str) or not 1<=len(alias)<=128 or any(c in alias for c in "\r\n") or alias in models:
            raise ValueError("invalid catalog")
        context=int(row.get("context_window",8192)); output=int(row.get("max_output_tokens",1024))
        if not 1 <= output < context <= 10000000: raise ValueError("invalid limits")
        models[alias]={"name":alias,"tool_call":True,"attachment":False,"modalities":{"input":["text"],"output":["text"]},"limit":{"context":context,"output":output}}
    provider=config["provider"]["prodhub"]
    provider["models"]=models;provider["options"]["baseURL"]=base
    chosen=sorted(models)[0]
    config["model"]="prodhub/"+chosen;config["small_model"]=config["model"]
    ready=True
except Exception:
    # Provider responses, URLs with credentials and token values must never be logged.
    print("Managed AI Gateway is unavailable or has no approved models; direct-provider fallback is disabled.", file=sys.stderr)
with open(path,"w") as f: json.dump(config,f,indent=2);f.write("\n")
os.chmod(path,0o600)
sys.exit(0 if ready else 1)
PYGATEWAY
}

entrypoint_file="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
if [ "${1:-}" = "--configure-gateway" ]; then
  configure_managed_gateway
  exit $?
fi

configure_opencode() {
  opencode_config_dir="${XDG_CONFIG_HOME:-/workspace/.config}/opencode"
  mkdir -p "$opencode_config_dir"
  cat > "$opencode_config_dir/opencode.json" <<'EOF'
{
  "$schema": "https://opencode.ai/config.json",
  "update": "notify",
  "share": "manual",
  "model": "opencode/muse-spark-1.3-contributor-free",
  "provider": {
    "opencode": {
      "models": {
        "muse-spark-1.3-contributor-free": {
          "options": {
            "reasoningEffort": "xhigh"
          }
        }
      }
    }
  },
  "permission": {
    "read": "allow",
    "edit": "allow",
    "glob": "allow",
    "grep": "allow",
    "list": "allow",
    "bash": {
      "*": "allow",
      "kubectl *": "deny"
    },
    "external_directory": "allow",
    "webfetch": "allow",
    "websearch": "allow"
  },
  "instructions": ["/workspace/prodhub-instructions.md"]
}
EOF
}

write_workspace_instructions() {
  cat > /workspace/prodhub-instructions.md <<EOF
# ProdHub preview requirements

When starting an application in this workspace, listen on \`0.0.0.0\` and use port \`${PORT}\` exactly. Do not select a fallback port. The public preview URL is: ${PRODHUB_PREVIEW_URL:-not assigned}. Keep the application running while the preview is needed.

Before saying the application is ready, verify that it responds locally on the required port. Run the project's available build, lint, or test command when practical, and fix clear failures before reporting completion. Do not claim that a feature works unless you have verified it.

## Static website delivery

When the user asks for a static website, landing page, game, or HTML-only prototype, default to a self-contained \`index.html\`: put the CSS in a \`<style>\` block and the JavaScript in a \`<script>\` block. Do not create local \`.css\` or \`.js\` files unless the user explicitly asks for a multi-file project. This avoids preview-proxy asset-path and MIME-type issues. Serve the directory with an HTTP server on the required port; do not open the HTML file directly.

Use relative asset paths only. Do not use absolute local paths. External assets must use HTTPS and should have a reasonable fallback if they are nonessential.

## Uploaded website assets

Users can upload JPG, PNG, GIF, and WebP images from AI Studio. Uploaded files are placed in
`/workspace/repository/assets`. Before building or changing a website, inspect that directory when the user has supplied imagery. Use the uploaded images in the implementation when they fit the request; do not replace supplied assets with stock placeholders unless the user asks.

Use the asset from the repository's `assets` directory with a relative path appropriate to the project (for example, `./assets/hero.png` in a static `index.html`, or import/copy it into the framework's public asset convention when needed). Never move uploaded assets outside the repository or delete them without the user's confirmation.

When persistent storage is enabled, uploaded assets survive workspace restarts. Without it, they are intentionally ephemeral; tell the user this in the completion report if their website depends on uploaded assets.

## Build from an idea

Start with a useful working version rather than waiting for every detail. If a missing detail prevents a meaningful implementation, ask only the smallest set of focused questions about the target user, main features, visual direction, data persistence, authentication, or external integrations.

Choose the lightest suitable stack. Prefer a self-contained static page for simple experiences; introduce a framework, database, or API only when it materially helps the requested outcome or the user asks for it. Keep the project structure clear and add a concise \`README.md\` with run and development instructions for non-trivial projects.

## Existing and persistent workspaces

Inspect the existing repository before changing it. Preserve the user's work, configuration, and dependencies; extend the current project instead of regenerating or replacing it. When a workspace restarts, resume from the existing source and project notes.

## Security and safe changes

Never place credentials, access tokens, or environment-variable values in frontend code, generated pages, commits, terminal output, or summaries. Do not transmit secrets to third-party services. Read existing environment configuration only when needed, and never print secret values.

Ask for confirmation before destructive file operations, database changes, dependency-wide upgrades, Git pushes, publishing, or other external side effects. Do not use \`kubectl\`.

## Completion report

When work is complete, provide a brief report with: what was built or changed; how it was verified; the preview URL; any limitations or required setup; and two or three useful next prompts the user can try. Keep the application running unless the user asks otherwise.
EOF
}

configure_opencode
if [ "${AI_GATEWAY_REQUIRED:-false}" = "true" ]; then
  configure_managed_gateway || true
fi
write_workspace_instructions

# Workspaces do not require an LLM gateway or automatically receive provider
# keys. Remove only the legacy managed cache; preserve user/project configuration.
if [ -f /workspace/.ai-env ] || [ -L /workspace/.ai-env ]; then
  if ! rm -f /workspace/.ai-env; then
    echo "Legacy provider credential cache could not be removed; it will not be loaded." >&2
  fi
fi
if [ "${AI_GATEWAY_REQUIRED:-false}" = "true" ]; then
  echo "Managed AI calls use ProdHub AI Gateway and administrator-approved models."
else
  echo "Provider API key injection is disabled. Configure AI access in your tool if needed."
fi

configure_opencode_command() {
  opencode_wrapper_dir="/workspace/.opencode/bin"
  opencode_search_path="${PATH#"$opencode_wrapper_dir:"}"
  opencode_bin="$(PATH="$opencode_search_path" command -v opencode 2>/dev/null || true)"
  if [ -z "$opencode_bin" ]; then
    return
  fi

  mkdir -p "$opencode_wrapper_dir"
  cat > "$opencode_wrapper_dir/opencode" <<EOF
#!/bin/sh
# Terminal exec starts a fresh shell; load user-managed project configuration.
if [ -f /workspace/repository/.env ]; then
  set -a
  . /workspace/repository/.env
  set +a
fi
if [ "${AI_GATEWAY_REQUIRED:-false}" = "true" ]; then
  sh "$entrypoint_file" --configure-gateway || exit 1
  export OPENCODE_CONFIG_CONTENT="\$(cat "$opencode_config_dir/opencode.json")"
  export OPENCODE_DISABLE_SHARE=1
  export OPENCODE_DISABLE_MODELS_FETCH=1
fi
exec "$opencode_bin" "\$@"
EOF
  chmod 0755 "$opencode_wrapper_dir/opencode"
}

configure_workspace_terminal() {
  opencode_wrapper_dir="/workspace/.opencode/bin"
  mkdir -p "$opencode_wrapper_dir"
  cat > "$opencode_wrapper_dir/prodhub-ai-terminal" <<'EOF'
#!/bin/sh

requested_shell="${1:-sh}"
case "$requested_shell" in
  bash|/bin/bash) shell_path=/bin/bash ;;
  *) shell_path=/bin/sh ;;
esac

cd /workspace/repository 2>/dev/null || cd /workspace
if [ -f /workspace/repository/.env ]; then
  set -a
  . /workspace/repository/.env
  set +a
fi
if [ -n "${GEMINI_API_KEY:-}" ] && [ -z "${GOOGLE_GENERATIVE_AI_API_KEY:-}" ]; then
  export GOOGLE_GENERATIVE_AI_API_KEY="$GEMINI_API_KEY"
fi

if [ "${PRODHUB_AUTOSTART_OPENCODE:-true}" != "false" ] && command -v opencode >/dev/null 2>&1; then
  printf '\nAI workspace ready. Starting OpenCode...\n\n'
  opencode
  exit_code=$?
  printf '\nOpenCode exited with status %s. Opening the workspace shell...\n\n' "$exit_code"
else
  printf '\nAI workspace ready. OpenCode auto-start is disabled or unavailable.\n\n'
fi

exec "$shell_path" -i
EOF
  chmod 0755 "$opencode_wrapper_dir/prodhub-ai-terminal"
}

set_workspace_ownership() {
  if [ "$(id -u)" -eq 0 ]; then
    chown -R 1001:1001 /workspace/repository
  fi
}

if [ "${AI_WORKSPACE_STANDALONE:-false}" = "true" ] || [ -z "${AI_REPOSITORY:-}" ]; then
  mkdir -p /workspace/repository
  set_workspace_ownership
  configure_opencode_command
  configure_workspace_terminal
  echo "Standalone AI workspace ready at /workspace/repository"
  echo "Preview URL: ${PRODHUB_PREVIEW_URL:-not assigned}; application port: ${PORT:-not assigned}"
  exec sleep infinity
fi

if ! python -c 'import json, os, urllib.request; h={"X-Service-Name":"cloudedge-deployer","uuid":os.environ["AI_USER_ID"]}; t=os.environ.get("AI_PRODHUB_TOKEN"); h["Authorization"]="Bearer "+t if t else None; h={k:v for k,v in h.items() if v}; u=os.environ["AI_PRODHUB_URL"].rstrip("/")+"/credentialProvider/scm-workspace/"+os.environ["AI_SCM_ID"]; d=json.load(urllib.request.urlopen(urllib.request.Request(u, headers=h), timeout=10)); metadata=json.loads(d["response"]["credentialMetadata"]); token=metadata.get("github_token") or metadata.get("gitlab_token") or metadata.get("bitbucket_app_password"); print("SCM credentials received: keys="+str(sorted(metadata.keys())), flush=True); print("SCM token: "+("****" if token else "<missing>")+" (length="+str(len(token or ""))+")", flush=True); open("/workspace/.scm-credential.json","w").write(d["response"]["credentialMetadata"])'; then
  echo "SCM credentials could not be loaded; continuing with the workspace available for debugging." >&2
fi
if ! python -c 'import json, os; d=json.load(open("/workspace/.scm-credential.json")); token=d.get("github_token") or d.get("gitlab_token") or d.get("bitbucket_app_password"); repo=os.environ["AI_REPOSITORY"].strip("/"); is_gitlab=bool(d.get("gitlab_token")); is_bitbucket=bool(d.get("bitbucket_app_password")); prefix=d.get("gitlab_group") if is_gitlab else (d.get("bitbucket_workspace") if is_bitbucket else (d.get("github_org") or d.get("github_owner"))); repo=repo if "/" in repo or not prefix else prefix.strip("/")+"/"+repo; base=d.get("gitlab_url","https://github.com").rstrip("/") if is_gitlab else ("https://bitbucket.org" if is_bitbucket else "https://github.com"); open("/workspace/.git-token","w").write(d.get("bitbucket_username","git")+"\n"+str(token or "")+"\n"); open("/workspace/.git-url","w").write(base+"/"+repo+".git") if token else (_ for _ in ()).throw(RuntimeError("SCM token was not found"))'; then
  echo "SCM clone configuration could not be prepared; continuing with the workspace available for debugging." >&2
fi

printf '#!/bin/sh\ncase "$1" in *Username*) sed -n "1p" /workspace/.git-token ;; *) sed -n "2p" /workspace/.git-token ;; esac\n' > /workspace/.git-askpass
chmod 0700 /workspace/.git-askpass
export GIT_ASKPASS=/workspace/.git-askpass GIT_TERMINAL_PROMPT=0
rm -rf /workspace/repository
# Agents operate on the current branch tip; fetching all history only increases
# startup time and EmptyDir usage. A full clone can still be explicitly requested.
git_clone_args="--single-branch --branch $AI_REPO_BRANCH"
if [ "${AI_WORKSPACE_FULL_GIT_HISTORY:-false}" != "true" ]; then
  git_clone_args="--depth 1 $git_clone_args"
fi
if ! git clone $git_clone_args "$(cat /workspace/.git-url)" /workspace/repository; then
  echo "Repository clone failed; keeping the container alive for debugging." >&2
  exec sleep infinity
fi
set_workspace_ownership
rm -f /workspace/.scm-credential.json /workspace/.git-token /workspace/.git-askpass /workspace/.git-url
configure_opencode_command
configure_workspace_terminal
echo "Repository ready at /workspace/repository"
if command -v opencode >/dev/null 2>&1; then
  echo "OpenCode CLI ready: $(opencode --version 2>/dev/null || echo version-unavailable)"
  echo "OpenCode will start automatically when the AI workspace terminal connects."
else
  echo "OpenCode CLI is not installed in this workspace image." >&2
fi
exec sleep infinity
