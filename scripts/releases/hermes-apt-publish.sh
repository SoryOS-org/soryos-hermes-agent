#!/usr/bin/env bash
# Build Hermes Desktop on GitHub Actions, publish its .deb to SoryOS APT,
# rebuild/sign Pages metadata, and test/deploy the Cloudflare APT Worker.
set -Eeuo pipefail

readonly HERMES_REPO="SoryOS-org/soryos-hermes-agent"
readonly APT_REPO="SoryOS-org/soryos-apt"
readonly PAGES_REPO="SoryOS-org/soryos-apt-pages"
readonly BUILD_WORKFLOW="hermes-desktop-deb.yml"
readonly PAGES_WORKFLOW="publish-pages.yml"
readonly GATEWAY_WORKFLOW="deploy-gateway.yml"
readonly GATEWAY_URL="https://soryos-apt-gateway.soryos621.workers.dev"
readonly PAGES_URL="https://soryos-org.github.io/soryos-apt-pages"

source_ref=""
build_run=""
release_tag=""
resume_release=""
mirror_tag=""
dry_run=false
assume_yes=false
timeout_seconds="${HERMES_APT_TIMEOUT:-5400}"
report_path=""
tmp_dir=""
last_percent=-1
last_progress_key=""
last_plain_update=0
spinner_index=0

declare -A step_state=(
  [preflight]="pending"
  [build]="pending"
  [artifact]="pending"
  [apt]="pending"
  [pages]="pending"
  [worker]="pending"
  [verify]="pending"
)
build_url=""
pages_url=""
worker_url=""
package_file=""
package_name=""
package_version=""
package_arch=""
package_sha=""
build_stamp_commit=""
selected_mirror=""
reuse_draft_release=false

usage() {
  cat <<'USAGE'
Usage: scripts/releases/hermes-apt-publish.sh [options]

Runs the full SoryOS Hermes Desktop release path:
  GitHub CI .deb build -> immutable APT release -> signed Pages index -> Worker

Options:
  --ref REF                 Hermes commit/branch/tag to build (default: local HEAD)
  --build-run ID            Reuse an existing successful/active GitHub build run
  --release-tag TAG         Use this new immutable APT release tag
  --resume-release TAG      Skip build/upload; republish Pages and Worker for TAG
  --mirror-tag TAG          Mirror release used for Pages (default: latest published)
  --report FILE             Write a Markdown + Mermaid run report (default: /tmp/opencode)
  --timeout SECONDS         Timeout for each GitHub Actions run (default: 5400)
  --dry-run                 Show the plan and preflight only; make no changes
  --yes                     Skip the interactive confirmation
  -h, --help                Show this help

The build runs on GitHub Actions. No local Desktop compilation is performed.
The APT signing key and Cloudflare credentials stay in their GitHub workflows.
USAGE
}

die() {
  printf 'Erreur: %s\n' "$*" >&2
  exit 1
}

while (($#)); do
  case "$1" in
    --ref) (($# >= 2)) || die "--ref attend une valeur"; source_ref="$2"; shift 2 ;;
    --build-run) (($# >= 2)) || die "--build-run attend un ID"; build_run="$2"; shift 2 ;;
    --release-tag) (($# >= 2)) || die "--release-tag attend un tag"; release_tag="$2"; shift 2 ;;
    --resume-release) (($# >= 2)) || die "--resume-release attend un tag"; resume_release="$2"; shift 2 ;;
    --mirror-tag) (($# >= 2)) || die "--mirror-tag attend un tag"; mirror_tag="$2"; shift 2 ;;
    --report) (($# >= 2)) || die "--report attend un chemin"; report_path="$2"; shift 2 ;;
    --timeout) (($# >= 2)) || die "--timeout attend un nombre de secondes"; timeout_seconds="$2"; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    --yes) assume_yes=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "option inconnue: $1" ;;
  esac
done

[[ -z "$resume_release" || -z "$build_run" ]] || die "--resume-release et --build-run sont incompatibles"
[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || die "--timeout doit être un entier positif"
[[ -z "$resume_release" || "$resume_release" =~ ^soryos-local-[A-Za-z0-9._-]+$ ]] \
  || die "tag de reprise invalide"
[[ -z "$release_tag" || "$release_tag" =~ ^soryos-local-[A-Za-z0-9._-]+$ ]] \
  || die "tag APT invalide"
[[ -z "$mirror_tag" || "$mirror_tag" =~ ^apt-mirror-[A-Za-z0-9._-]+$ ]] \
  || die "tag miroir invalide"

use_color=false
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then use_color=true; fi
color() {
  local code="$1" text="$2"
  if [[ "$use_color" == true ]]; then printf '\033[%sm%s\033[0m' "$code" "$text"; else printf '%s' "$text"; fi
}

show_diagram() {
  printf '\n'
  color '1;36' '  Hermes Desktop → SoryOS APT'; printf '\n'
  printf '  ┌────────────────┐    ┌────────────────┐    ┌────────────────┐    ┌────────────────┐\n'
  printf '  │ 1  Build .deb  │───▶│ 2  APT release │───▶│ 3 Pages + GPG  │───▶│ 4 Worker + test│\n'
  printf '  └────────────────┘    └────────────────┘    └────────────────┘    └────────────────┘\n\n'
}

render_progress() {
  local percent="$1" label="$2" filled empty bar now key spinner
  ((percent > 100)) && percent=100
  ((percent < 0)) && percent=0
  key="$percent|$label"
  filled=$((percent / 5))
  empty=$((20 - filled))
  printf -v bar '%*s' "$filled" ''
  bar="${bar// /█}"
  printf -v empty '%*s' "$empty" ''
  empty="${empty// /·}"
  if [[ -t 1 ]]; then
    [[ "$key" == "$last_progress_key" ]] && return 0
    local -a spinners=('|' '/' '-' '\')
    spinner="${spinners[$spinner_index]}"
    spinner_index=$(((spinner_index + 1) % ${#spinners[@]}))
    printf '\r\033[2K  %s %3d%% [%s%s] %s' "$spinner" "$percent" "$bar" "$empty" "$label"
  else
    now="$(date +%s)"
    if [[ "$percent" == "$last_percent" ]] && ((now - last_plain_update < 30)); then return 0; fi
    printf '  %3d%% [%s%s] %s\n' "$percent" "$bar" "$empty" "$label"
    last_plain_update="$now"
  fi
  last_percent="$percent"
  last_progress_key="$key"
}

progress_line() {
  local percent="$1" label="$2"
  render_progress "$percent" "$label"
}

complete_progress_line() {
  if [[ -t 1 ]]; then printf '\n'; fi
}

write_report() {
  [[ -n "$report_path" ]] || return 0
  mkdir -p "$(dirname "$report_path")"
  {
    printf '# Publication Hermes Desktop vers SoryOS APT\n\n'
    printf '```mermaid\nflowchart LR\n  CI["Build CI .deb: %s"] --> APT["Release APT: %s"]\n' \
      "${step_state[build]}" "${release_tag:-${resume_release:-non défini}}"
    printf '  APT --> Pages["Pages + signature GPG: %s"] --> Worker["Tests + Cloudflare Worker: %s"]\n' \
      "${step_state[pages]}" "${step_state[worker]}"
    printf '```\n\n'
    printf '| Étape | État |\n|---|---|\n'
    printf '| Préflight | %s |\n' "${step_state[preflight]}"
    printf '| Build GitHub Actions | %s |\n' "${step_state[build]}"
    printf '| Artifact `.deb` | %s |\n' "${step_state[artifact]}"
    printf '| Release APT | %s |\n' "${step_state[apt]}"
    printf '| Pages + signature GPG | %s |\n' "${step_state[pages]}"
    printf '| Tests + Worker Cloudflare | %s |\n' "${step_state[worker]}"
    printf '| Vérification publique | %s |\n\n' "${step_state[verify]}"
    [[ -n "$package_name" ]] && printf -- '- Paquet : `%s` version `%s`, architecture `%s`\n' \
      "$package_name" "$package_version" "$package_arch"
    [[ -n "$package_sha" ]] && printf -- '- SHA-256 : `%s`\n' "$package_sha"
    [[ -n "$release_tag" ]] && printf -- '- Release APT : `%s`\n' "$release_tag"
    [[ -n "$build_url" ]] && printf -- '- Run build : %s\n' "$build_url"
    [[ -n "$pages_url" ]] && printf -- '- Run Pages : %s\n' "$pages_url"
    [[ -n "$worker_url" ]] && printf -- '- Run Worker : %s\n' "$worker_url"
    [[ -n "$selected_mirror" ]] && printf -- '- Miroir Pages : `%s`\n' "$selected_mirror"
  } > "$report_path"
  printf '\nRapport Markdown : %s\n' "$report_path"
}

cleanup() {
  local status=$?
  trap - EXIT
  write_report || true
  [[ -z "$tmp_dir" ]] || rm -rf -- "$tmp_dir"
  exit "$status"
}
trap cleanup EXIT

require_tools() {
  local command
  for command in gh jq git dpkg-deb sha256sum curl gpgv xz awk tar base64 grep; do
    command -v "$command" >/dev/null 2>&1 || die "outil requis absent: $command"
  done
}

gh_read_retry() {
  local attempt delay error_file error_text
  error_file="$tmp_dir/gh-read-error.log"
  for attempt in 1 2 3 4 5; do
    if gh "$@" 2>"$error_file"; then
      rm -f "$error_file"
      return 0
    fi
    error_text="$(cat "$error_file")"
    if ! grep -Eqi 'TLS handshake timeout|context deadline exceeded|connection reset|temporary failure|timed out|HTTP 429|HTTP 50[234]|rate limit' <<< "$error_text" \
      || ((attempt == 5)); then
      printf '%s\n' "$error_text" >&2
      rm -f "$error_file"
      return 1
    fi
    delay=$((attempt * 2))
    printf 'GitHub API temporairement indisponible; nouvel essai dans %ss (%s/5).\n' \
      "$delay" "$attempt" >&2
    sleep "$delay"
  done
}

desktop_version_at() {
  local ref="$1" encoded
  encoded="$(gh api "repos/$HERMES_REPO/contents/apps/desktop/package.json?ref=$ref" --jq '.content')"
  printf '%s' "$encoded" | base64 --decode | jq -r '.version'
}

latest_mirror_tag() {
  gh release list --repo "$APT_REPO" --limit 200 \
    --json tagName,isDraft,isPrerelease,publishedAt \
    --jq '[.[] | select((.isDraft|not) and (.isPrerelease|not) and (.tagName|startswith("apt-mirror-")))] | sort_by(.publishedAt, .tagName) | .[-1].tagName // empty'
}

next_release_tag() {
  local version="$1" n=1 candidate releases
  releases="$(gh release list --repo "$APT_REPO" --limit 200 --json tagName)"
  while :; do
    candidate="soryos-local-hermes-${version}-${n}"
    if ! jq -e --arg tag "$candidate" 'any(.[]; .tagName == $tag)' <<< "$releases" >/dev/null; then
      printf '%s' "$candidate"
      return
    fi
    n=$((n + 1))
  done
}

dispatch_workflow() {
  local repo="$1" workflow="$2"; shift 2
  local before run_id attempt
  before="$(gh run list --repo "$repo" --workflow "$workflow" --limit 1 \
    --json databaseId --jq '.[0].databaseId // 0')"
  [[ "$before" =~ ^[0-9]+$ ]] || before=0
  gh workflow run "$workflow" --repo "$repo" --ref main "$@" >/dev/null
  for ((attempt = 0; attempt < 30; attempt++)); do
    run_id="$(gh run list --repo "$repo" --workflow "$workflow" --limit 30 \
      --json databaseId,event --jq "[.[] | select(.databaseId > $before and .event == \"workflow_dispatch\")] | sort_by(.databaseId) | .[-1].databaseId // empty")"
    [[ -n "$run_id" ]] && break
    sleep 2
  done
  [[ -n "${run_id:-}" ]] || die "dispatch effectué, mais run introuvable: $repo/$workflow"
  printf '%s' "$run_id"
}

wait_for_run() {
  local repo="$1" run_id="$2" label="$3" from="$4" to="$5"
  local started now elapsed snapshot status conclusion url done total percent
  started="$(date +%s)"
  while :; do
    snapshot="$(gh_read_retry run view "$run_id" --repo "$repo" --json status,conclusion,url,jobs)"
    status="$(jq -r '.status' <<< "$snapshot")"
    conclusion="$(jq -r '.conclusion // ""' <<< "$snapshot")"
    url="$(jq -r '.url // ""' <<< "$snapshot")"
    if [[ "$status" == completed ]]; then
      if [[ "$conclusion" != success ]]; then
        progress_line "$from" "$label en échec (run #$run_id)"
        complete_progress_line
        printf 'Échec Actions : %s\n' "$url" >&2
        printf 'Logs : gh run view %s --repo %s --log-failed\n' "$run_id" "$repo" >&2
        return 1
      fi
      progress_line "$to" "$label terminé"
      complete_progress_line
      return 0
    fi
    now="$(date +%s)"
    elapsed=$((now - started))
    ((elapsed <= timeout_seconds)) || die "timeout de ${timeout_seconds}s pour $label (run #$run_id)"
    total="$(jq '[.jobs[].steps[]?] | length' <<< "$snapshot")"
    done="$(jq '[.jobs[].steps[]? | select(.status == "completed")] | length' <<< "$snapshot")"
    if ((total > 0)); then
      percent=$((from + (done * (to - from - 1) / total)))
    else
      percent="$from"
    fi
    local runner_state
    case "$status" in
      queued|waiting|requested) runner_state="runner GitHub en attente" ;;
      in_progress) runner_state="CI en cours" ;;
      *) runner_state="CI: $status" ;;
    esac
    progress_line "$percent" "$label · $runner_state · run #$run_id · ${elapsed}s"
    sleep 5
  done
}

validate_deb() {
  local dir="$1" expected_version="$2" files stamp_path stamp_json
  shopt -s nullglob
  files=("$dir"/*.deb)
  shopt -u nullglob
  ((${#files[@]} == 1)) || die "l'artifact doit contenir un unique .deb; trouvé ${#files[@]}"
  package_file="${files[0]}"
  package_name="$(dpkg-deb --field "$package_file" Package)"
  package_version="$(dpkg-deb --field "$package_file" Version)"
  package_arch="$(dpkg-deb --field "$package_file" Architecture)"
  [[ "$package_name" == soryos-hermes-agent ]] || die "nom Debian inattendu: $package_name"
  [[ "$package_version" == "$expected_version" ]] || die "version inattendue: $package_version (attendue $expected_version)"
  [[ "$package_arch" == amd64 ]] || die "architecture inattendue: $package_arch"
  stamp_path="$(dpkg-deb --fsys-tarfile "$package_file" | tar -tf - \
    | awk '/(^|\/)resources\/install-stamp\.json$/ && !found { print; found = 1 }')"
  [[ -n "$stamp_path" ]] || die "install-stamp.json absent du .deb"
  stamp_json="$(dpkg-deb --fsys-tarfile "$package_file" | tar -xOf - "$stamp_path")"
  build_stamp_commit="$(jq -r '.commit // empty' <<< "$stamp_json")"
  [[ "$build_stamp_commit" =~ ^[0-9a-f]{40}$ ]] || die "commit source invalide dans install-stamp.json"
  if [[ -n "$source_ref" && "$source_ref" != "$build_stamp_commit" ]]; then
    die "le .deb provient de $build_stamp_commit, pas du commit demandé $source_ref"
  fi
  source_ref="$build_stamp_commit"
  package_sha="$(sha256sum "$package_file" | awk '{print $1}')"
}

confirm_plan() {
  local display_ref="$source_ref"
  [[ -n "$display_ref" ]] || display_ref="commit source vérifié dans l'artifact"
  printf '\n'
  printf '  Source Hermes     : %s\n' "$display_ref"
  printf '  Release APT       : %s\n' "${release_tag:-${resume_release:-à calculer}}"
  printf '  Miroir Pages      : %s\n' "$selected_mirror"
  printf '  Publication       : APT signé → Pages → Worker Cloudflare\n'
  if [[ "$dry_run" == true ]]; then
    printf '\nMode dry-run : aucun build ni publication ne sera déclenché.\n'
    return
  fi
  [[ "$assume_yes" == true ]] && return
  [[ -t 0 ]] || die "confirmation interactive requise; relance avec --yes après vérification du plan"
  local answer
  printf '\nLancer toutes les étapes ci-dessus ? (oui/non) '
  read -r answer
  [[ "${answer,,}" =~ ^(oui|o|yes|y)$ ]] || die "annulé"
}

verify_public_index() {
  local keyring="$tmp_dir/soryos-keyring.gpg" inrelease="$tmp_dir/InRelease"
  local packages="$tmp_dir/Packages.xz" stanza found
  curl --fail --location --silent --show-error \
    "https://raw.githubusercontent.com/SoryOS-org/soryos-apt/main/keys/soryos-archive-keyring.gpg" \
    --output "$keyring"
  curl --fail --location --silent --show-error "$PAGES_URL/dists/soryos-stable/InRelease" \
    --output "$inrelease"
  gpgv --keyring "$keyring" "$inrelease" >/dev/null
  curl --fail --location --silent --show-error \
    "$GATEWAY_URL/dists/soryos-stable/main/binary-amd64/Packages.xz" --output "$packages"
  stanza="$(xz -dc "$packages" | awk -v p="$package_name" -v v="$package_version" '
    BEGIN { RS = ""; FS = "\n" }
    {
      pkg = ver = arch = filename = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^Package: /) pkg = substr($i, 10)
        else if ($i ~ /^Version: /) ver = substr($i, 10)
        else if ($i ~ /^Architecture: /) arch = substr($i, 15)
        else if ($i ~ /^Filename: /) filename = substr($i, 11)
      }
      if (pkg == p && ver == v && arch == "amd64") {
        print filename
        found = 1
      }
    }
    END { if (!found) exit 1 }
  ')" || die "le paquet n'apparait pas dans l'index APT signé"
  [[ "$stanza" == pool/main/* ]] || die "Filename APT inattendu: $stanza"
  curl --fail --location --silent --show-error --head --max-time 60 \
    "$GATEWAY_URL/$stanza" >/dev/null || die "le Worker ne sert pas le .deb publié"
}

main() {
  require_tools
  mkdir -p "${TMPDIR:-/tmp/opencode}"
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp/opencode}/hermes-apt.XXXXXXXX")"
  if [[ -z "$source_ref" && -z "$resume_release" && -z "$build_run" ]]; then
    source_ref="$(git rev-parse HEAD 2>/dev/null || gh api "repos/$HERMES_REPO/commits/main" --jq '.sha')"
  fi
  if [[ -n "$resume_release" ]]; then
    release_tag="$resume_release"
  fi

  progress_line 3 "Préflight GitHub"
  gh api user >/dev/null
  gh api "repos/$HERMES_REPO" >/dev/null
  gh api "repos/$APT_REPO" >/dev/null
  gh api "repos/$PAGES_REPO" >/dev/null
  gh workflow view "$BUILD_WORKFLOW" --repo "$HERMES_REPO" >/dev/null
  gh workflow view "$PAGES_WORKFLOW" --repo "$PAGES_REPO" >/dev/null
  gh workflow view "$GATEWAY_WORKFLOW" --repo "$APT_REPO" >/dev/null
  step_state[preflight]="success"

  if [[ -z "$resume_release" ]]; then
    if [[ -n "$source_ref" ]]; then
      local resolved_ref
      resolved_ref="$(gh api "repos/$HERMES_REPO/commits/$source_ref" --jq '.sha')" \
        || die "le commit Hermes $source_ref n'est pas accessible sur GitHub; pousse-le d'abord"
      source_ref="$resolved_ref"
      package_version="$(desktop_version_at "$source_ref")"
    else
      local latest_ref
      latest_ref="$(gh api "repos/$HERMES_REPO/commits/main" --jq '.sha')"
      package_version="$(desktop_version_at "$latest_ref")"
    fi
    [[ "$package_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version Desktop invalide: $package_version"
    selected_mirror="${mirror_tag:-$(latest_mirror_tag)}"
    [[ "$selected_mirror" =~ ^apt-mirror-[A-Za-z0-9._-]+$ ]] || die "aucun release apt-mirror publié trouvé"
    release_tag="${release_tag:-$(next_release_tag "$package_version")}"
    [[ "$release_tag" =~ ^soryos-local-hermes-${package_version}-[0-9]+$ ]] \
      || die "le tag doit suivre soryos-local-hermes-${package_version}-N"
    if gh_read_retry release view "$release_tag" --repo "$APT_REPO" >/dev/null 2>&1; then
      if [[ -n "$build_run" ]]; then
        local existing_release
        existing_release="$(gh_read_retry release view "$release_tag" --repo "$APT_REPO" --json isDraft,assets)"
        [[ "$(jq -r '.isDraft' <<< "$existing_release")" == true ]] \
          || die "la release $release_tag existe déjà et n'est pas un brouillon"
        [[ "$(jq --arg name "Hermes-${package_version}-linux-amd64.deb" \
          '[.assets[] | select(.name != $name)] | length' <<< "$existing_release")" == 0 ]] \
          || die "la release $release_tag contient un asset inattendu; reprise manuelle requise"
        reuse_draft_release=true
      else
        die "la release $release_tag existe déjà; choisis un nouveau suffixe ou reprends le build avec --build-run"
      fi
    fi
  else
    selected_mirror="${mirror_tag:-$(latest_mirror_tag)}"
    [[ "$selected_mirror" =~ ^apt-mirror-[A-Za-z0-9._-]+$ ]] || die "aucun release apt-mirror publié trouvé"
  fi
  report_path="${report_path:-${TMPDIR:-/tmp/opencode}/hermes-apt-${release_tag}.md}"

  show_diagram
  confirm_plan
  if [[ "$dry_run" == true ]]; then
    step_state[build]="not-run"
    step_state[artifact]="not-run"
    step_state[apt]="not-run"
    step_state[pages]="not-run"
    step_state[worker]="not-run"
    step_state[verify]="not-run"
    progress_line 5 "Plan vérifié · aucun effet de bord"
    complete_progress_line
    return
  fi

  if [[ -n "$resume_release" ]]; then
    progress_line 10 "Reprise de la release APT $release_tag"
    local resume_info expected_sha asset_name asset_size asset_sha
    resume_info="$(gh_read_retry release view "$release_tag" --repo "$APT_REPO" --json isDraft,body,assets)"
    [[ "$(jq -r '.assets | length' <<< "$resume_info")" == 1 ]] \
      || die "la release doit contenir exactement un asset"
    expected_sha="$(jq -r '.body | capture("SHA-256: (?<sha>[0-9a-fA-F]{64})").sha // empty' <<< "$resume_info")"
    [[ "$expected_sha" =~ ^[0-9a-fA-F]{64}$ ]] \
      || die "SHA-256 absent ou invalide dans les notes de release"
    asset_name="$(jq -r '.assets[0].name' <<< "$resume_info")"
    asset_size="$(jq -r '.assets[0].size' <<< "$resume_info")"
    asset_sha="$(jq -r '(.assets[0].digest // "") | sub("^sha256:"; "")' <<< "$resume_info")"
    [[ "$asset_name" == Hermes-*.deb && "$asset_size" =~ ^[1-9][0-9]*$ ]] \
      || die "métadonnées de l'asset Debian invalides"
    [[ -z "$asset_sha" || "${asset_sha,,}" == "${expected_sha,,}" ]] \
      || die "SHA-256 API différent du SHA consigné; brouillon conservé"
    package_name="$(jq -r '.body | split("Package: ")[1] | split("\n")[0]' <<< "$resume_info")"
    package_version="$(jq -r '.body | split("Version: ")[1] | split("\n")[0]' <<< "$resume_info")"
    package_arch="$(jq -r '.body | split("Architecture: ")[1] | split("\n")[0]' <<< "$resume_info")"
    package_sha="$expected_sha"
    [[ "$package_name" == soryos-hermes-agent && "$package_arch" == amd64 ]] \
      || die "identité Debian invalide dans les notes de release"
    [[ "$release_tag" =~ ^soryos-local-hermes-${package_version}-[0-9]+$ ]] \
      || die "la release $release_tag ne correspond pas à Hermes $package_version"
    step_state[build]="skipped (reprise)"
    step_state[artifact]="success (asset CI validé avant upload; SHA des notes vérifié)"
    if [[ "$(jq -r '.isDraft' <<< "$resume_info")" == true ]]; then
      gh release edit "$release_tag" --repo "$APT_REPO" --draft=false
      step_state[apt]="success (brouillon validé et publié)"
    else
      step_state[apt]="success (déjà publié)"
    fi
  else
    local run_id
    if [[ -n "$build_run" ]]; then
      run_id="$build_run"
    else
      progress_line 8 "Dispatch du build GitHub Actions"
      run_id="$(dispatch_workflow "$HERMES_REPO" "$BUILD_WORKFLOW" -f "ref=$source_ref")"
    fi
    build_url="https://github.com/$HERMES_REPO/actions/runs/$run_id"
    wait_for_run "$HERMES_REPO" "$run_id" "Build .deb CI" 10 55
    step_state[build]="success"
    progress_line 58 "Téléchargement de l'artifact CI"
    local download_attempt download_dir download_error
    for download_attempt in 1 2 3 4 5; do
      download_dir="$tmp_dir/ci-artifact-$download_attempt"
      mkdir -p "$download_dir"
      if gh run download "$run_id" --repo "$HERMES_REPO" \
        --name "soryos-hermes-agent_${package_version}_amd64" --dir "$download_dir" \
        2>"$tmp_dir/download-error.log"; then
        break
      fi
      download_error="$(cat "$tmp_dir/download-error.log")"
      if ((download_attempt == 5)) \
        || ! grep -Eqi 'connection reset|TLS handshake timeout|temporary failure|timed out|unexpected EOF|i/o timeout' \
          <<< "$download_error"; then
        printf '%s\n' "$download_error" >&2
        die "impossible de télécharger l'artifact CI"
      fi
      printf 'Téléchargement CI interrompu; nouvel essai (%s/5).\n' "$download_attempt" >&2
      sleep $((download_attempt * 3))
    done
    validate_deb "$download_dir" "$package_version"
    step_state[artifact]="success"

    progress_line 65 "Création de la release APT immuable"
    local remote_sha release_json notes_file remote_dir existing_asset
    notes_file="$tmp_dir/release-notes.md"
    cat > "$notes_file" <<NOTES
Hermes Desktop Debian package built by GitHub Actions from ${source_ref}.

Package: ${package_name}
Version: ${package_version}
Architecture: ${package_arch}
SHA-256: ${package_sha}
NOTES
    if [[ "$reuse_draft_release" != true ]]; then
      gh release create "$release_tag" --repo "$APT_REPO" --draft \
        --title "Hermes Desktop $package_version for SoryOS" --notes-file "$notes_file"
    fi
    release_json="$(gh_read_retry release view "$release_tag" --repo "$APT_REPO" --json assets)"
    existing_asset="$(jq -r --arg name "$(basename "$package_file")" \
      '[.assets[] | select(.name == $name)] | length' <<< "$release_json")"
    [[ "$existing_asset" == 0 || "$existing_asset" == 1 ]] \
      || die "plusieurs assets du même nom dans $release_tag"
    if [[ "$existing_asset" == 0 ]]; then
      local upload_attempt
      for upload_attempt in 1 2 3 4 5; do
        if gh release upload "$release_tag" --repo "$APT_REPO" "$package_file"; then
          break
        fi
        release_json="$(gh_read_retry release view "$release_tag" --repo "$APT_REPO" --json assets)" \
          || die "upload incertain; impossible de vérifier les assets de $release_tag"
        existing_asset="$(jq -r --arg name "$(basename "$package_file")" \
          '[.assets[] | select(.name == $name)] | length' <<< "$release_json")"
        [[ "$existing_asset" == 0 || "$existing_asset" == 1 ]] \
          || die "plusieurs assets du même nom dans $release_tag"
        [[ "$existing_asset" == 1 ]] && break
        if ((upload_attempt == 5)); then
          die "échec de l'upload après 5 tentatives; release laissée en brouillon"
        fi
        printf 'Upload GitHub échoué sans asset distant; nouvel essai (%s/5).\n' "$upload_attempt" >&2
        sleep $((upload_attempt * 3))
      done
    fi
    remote_sha="$(jq -r --arg name "$(basename "$package_file")" \
      '.assets[] | select(.name == $name) | (.digest // "") | sub("^sha256:"; "")' <<< "$release_json")"
    if [[ -z "$remote_sha" ]]; then
      remote_dir="$tmp_dir/remote-asset"
      mkdir -p "$remote_dir"
      gh_read_retry release download "$release_tag" --repo "$APT_REPO" \
        --pattern "$(basename "$package_file")" --dir "$remote_dir" \
        || die "asset distant introuvable pour vérifier son SHA-256"
      remote_sha="$(sha256sum "$remote_dir/$(basename "$package_file")" | awk '{print $1}')"
    fi
    [[ "${remote_sha,,}" == "${package_sha,,}" ]] \
      || die "SHA-256 distant différent; release laissée en brouillon"
    gh release edit "$release_tag" --repo "$APT_REPO" --draft=false
    step_state[apt]="success"
  fi

  if [[ -n "$resume_release" ]]; then
    selected_mirror="${mirror_tag:-$(latest_mirror_tag)}"
  fi
  progress_line 72 "Dispatch Pages : génération et signature GPG"
  local pages_run
  pages_run="$(dispatch_workflow "$PAGES_REPO" "$PAGES_WORKFLOW" \
    -f "release_tag=$selected_mirror" -f "package_release_tag=$release_tag")"
  pages_url="https://github.com/$PAGES_REPO/actions/runs/$pages_run"
  wait_for_run "$PAGES_REPO" "$pages_run" "Pages + index APT signé" 73 89
  step_state[pages]="success"

  progress_line 91 "Dispatch Worker : tests, intégration APT et déploiement"
  local worker_run
  worker_run="$(dispatch_workflow "$APT_REPO" "$GATEWAY_WORKFLOW")"
  worker_url="https://github.com/$APT_REPO/actions/runs/$worker_run"
  wait_for_run "$APT_REPO" "$worker_run" "Worker Cloudflare" 91 98
  step_state[worker]="success"

  progress_line 99 "Vérification de la signature et du paquet via le Worker"
  verify_public_index
  step_state[verify]="success"
  progress_line 100 "Publication complète"
  complete_progress_line
  printf '\n'
  color '1;32' "Terminé : $package_name $package_version ($package_arch)"
  printf '\nAPT : %s/dists/soryos-stable/\n' "$GATEWAY_URL"
  printf 'Release : https://github.com/%s/releases/tag/%s\n' "$APT_REPO" "$release_tag"
  printf 'Build : %s\nPages : %s\nWorker : %s\n' "$build_url" "$pages_url" "$worker_url"
}

main "$@"
