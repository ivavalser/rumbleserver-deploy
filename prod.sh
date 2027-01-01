#!/bin/bash
set -e

# Деплой и обновление Rumble Server из готового образа GHCR.
# Использование:
#   ./prod.sh                  # версия stable
#   VERSION=1.0.0 ./prod.sh    # конкретная версия / откат
#   RUMBLE_KEY=xxx ./prod.sh   # перелогиниться новым ключом
#   SKIP_IMAGE_PRUNE=1 ./prod.sh  # не удалять старые Docker-образы

REGISTRY="ghcr.io"
GHCR_USER="${GHCR_USER:-rmbldeploy}"

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$INSTALL_DIR"

echo "🚀 Rumble Server (prod, образ из GHCR)..."

if docker compose version &> /dev/null; then
    DOCKER_COMPOSE="docker compose"
elif command -v docker-compose &> /dev/null; then
    DOCKER_COMPOSE="docker-compose"
else
    echo "❌ Docker Compose не установлен."
    echo "   sudo apt-get install docker-compose-plugin"
    exit 1
fi

if [ ! -f .env ]; then
    echo "❌ Нет .env. Создай его:"
    echo "   cp env.example .env && nano .env"
    exit 1
fi

if ! grep -q "^SECRET_KEY=" .env || grep -q "SECRET_KEY=your-secret-key" .env; then
    echo "🔑 Генерирую SECRET_KEY..."
    SECRET_KEY=$(openssl rand -base64 50 | tr -d "=+/" | cut -c1-50)
    if grep -q "^SECRET_KEY=" .env; then
        awk -v key="$SECRET_KEY" '/^SECRET_KEY=/ {print "SECRET_KEY=" key; next} {print}' .env > .env.tmp && mv .env.tmp .env
    else
        echo "SECRET_KEY=$SECRET_KEY" >> .env
    fi
    echo "✅ SECRET_KEY сгенерирован"
fi

mkdir -p backups

if [ -n "$RUMBLE_KEY" ]; then
    echo "🔐 Логин в $REGISTRY как $GHCR_USER..."
    echo "$RUMBLE_KEY" | docker login "$REGISTRY" -u "$GHCR_USER" --password-stdin
elif ! grep -q "$REGISTRY" "${DOCKER_CONFIG:-$HOME/.docker}/config.json" 2>/dev/null; then
    echo "🔐 Нет доступа к $REGISTRY. Вставь ключ, выданный мейнтейнером."
    read -rsp "   Ключ: " RUMBLE_KEY; echo
    echo "$RUMBLE_KEY" | docker login "$REGISTRY" -u "$GHCR_USER" --password-stdin
fi

_rmbl_prod_domain() {
    local d allowed part
    d="$(grep -E '^TURN_REALM=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '[:space:]')"
    if [ -n "$d" ]; then
        echo "$d"
        return
    fi
    allowed="$(grep -E '^ALLOWED_HOSTS=' .env 2>/dev/null | head -1 | cut -d= -f2-)"
    IFS=',' read -ra parts <<< "$allowed"
    for part in "${parts[@]}"; do
        part="${part#"${part%%[![:space:]]*}"}"
        part="${part%"${part##*[![:space:]]}"}"
        if [ -n "$part" ] && [ "$part" != "localhost" ] && [ "$part" != "127.0.0.1" ]; then
            echo "$part"
            return
        fi
    done
}

_run_setup_turn=0
_setup_turn_args=()
if [ -x ./setup-turn.sh ] && ! grep -qE '^TURN_AUTO_SETUP=false' .env 2>/dev/null; then
    if grep -qE '^COTURN_AUTH_SECRET=.+' .env 2>/dev/null || grep -qE '^TURN_AUTO_SETUP=(true|1)' .env 2>/dev/null; then
        _run_setup_turn=1
        _setup_turn_args=(--quiet)
    else
        _domain="$(_rmbl_prod_domain)"
        if [ -n "$_domain" ] && [ -f "/etc/letsencrypt/live/${_domain}/fullchain.pem" ]; then
            echo "🔀 HTTPS для ${_domain} — настраиваю TURN автоматически (TURN_AUTO_SETUP=false в .env чтобы отключить)"
            _run_setup_turn=1
            _setup_turn_args=(--auto --quiet)
        fi
    fi
fi
if [ "$_run_setup_turn" -eq 1 ]; then
    if grep -qE '^TURN_SKIP=(true|1)' .env 2>/dev/null; then
        echo "⏭️  TURN setup skipped (TURN_SKIP in .env)"
    else
        ./setup-turn.sh "${_setup_turn_args[@]}"
    fi
fi

COMPOSE="$DOCKER_COMPOSE --env-file .env -f docker-compose.yml"
COMPOSE_PROFILES="${COMPOSE_PROFILES:-local-db,local-redis}"
if grep -qE '^COTURN_AUTH_SECRET=.+' .env 2>/dev/null; then
    case ",${COMPOSE_PROFILES}," in
        *,turn,*) ;;
        *) COMPOSE_PROFILES="${COMPOSE_PROFILES},turn" ;;
    esac
    if [ ! -f coturn/certs/fullchain.pem ]; then
        echo "⚠️  coturn/certs/fullchain.pem missing — coturn runs without TLS (turns:5349 off until cert hook runs)."
    fi
fi

_rmbl_norm_id() {
    local id="${1#sha256:}"
    printf '%s' "$id"
}

_rmbl_human_bytes() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KB MB GB TB", u, " ")
        i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]
        else printf "%.1f %s", b, u[i]
    }'
}

_rmbl_container_status() {
    docker inspect --format '{{.State.Status}}' "$1" 2>/dev/null || true
}

# container_name values from docker-compose.yml for services active under COMPOSE_PROFILES.
_rmbl_expected_container_names() {
    local profiles=",${COMPOSE_PROFILES},"
    awk -v profiles="$profiles" '
        function is_active(p,    n, a, i, x) {
            if (p == "") return 1
            n = split(p, a, /[][", \t]+/)
            for (i = 1; i <= n; i++) {
                x = a[i]
                if (x != "" && index(profiles, "," x ",") > 0) return 1
            }
            return 0
        }
        function flush() {
            if (cname != "" && is_active(profs)) print cname
            svc = ""; profs = ""; cname = ""
        }
        /^services:[[:space:]]*$/ { in_svc = 1; next }
        /^[A-Za-z]/ {
            if (in_svc) flush()
            in_svc = 0
        }
        in_svc && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
            flush()
            next
        }
        in_svc && /^[[:space:]]+container_name:[[:space:]]*/ {
            cname = $2
            gsub(/["'\'']/, "", cname)
        }
        in_svc && /^[[:space:]]+profiles:[[:space:]]*/ {
            profs = $0
        }
        END { if (in_svc) flush() }
    ' docker-compose.yml
}

_rmbl_required_app_containers_running() {
    local name status
    for name in rumbleserver_web rumbleserver_worker rumbleserver_push_worker; do
        status="$(_rmbl_container_status "$name")"
        if [ "$status" != "running" ]; then
            echo "   $name: ${status:-missing}"
            return 1
        fi
    done
    return 0
}

_rmbl_stack_containers_running() {
    local name status expected
    local failed=0

    if ! _rmbl_required_app_containers_running; then
        failed=1
    fi

    expected="$(_rmbl_expected_container_names || true)"
    while IFS= read -r name; do
        [ -z "$name" ] && continue
        case "$name" in
            rumbleserver_web|rumbleserver_worker|rumbleserver_push_worker) continue ;;
        esac
        status="$(_rmbl_container_status "$name")"
        if [ "$status" != "running" ]; then
            echo "   $name: ${status:-missing}"
            failed=1
        fi
    done <<< "$expected"

    # Future compose services: any existing rumbleserver* container must be running.
    while IFS= read -r name; do
        [ -z "$name" ] && continue
        if printf '%s\n' "$expected" | grep -Fxq "$name"; then
            continue
        fi
        case "$name" in
            rumbleserver_web|rumbleserver_worker|rumbleserver_push_worker) continue ;;
        esac
        status="$(_rmbl_container_status "$name")"
        if [ "$status" != "running" ]; then
            echo "   $name: ${status:-missing}"
            failed=1
        fi
    done < <(docker ps -a --filter name=rumbleserver --format '{{.Names}}' 2>/dev/null || true)

    [ "$failed" -eq 0 ]
}

_rmbl_wait_stack_running() {
    local attempt detail
    for attempt in 1 2 3 4 5; do
        detail="$(_rmbl_stack_containers_running 2>&1)" && return 0
        if [ "$attempt" -lt 5 ]; then
            sleep 1
        fi
    done
    printf '%s\n' "$detail"
    return 1
}

_rmbl_collect_used_image_ids() {
    local cid img
    while IFS= read -r cid; do
        [ -z "$cid" ] && continue
        img="$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null || true)"
        [ -z "$img" ] && continue
        _rmbl_norm_id "$img"
        printf '\n'
    done < <(docker ps -aq --no-trunc 2>/dev/null || true)
    return 0
}

_rmbl_image_is_rumbleserver() {
    local id="$1"
    local ref
    while IFS= read -r ref; do
        [ -z "$ref" ] && continue
        case "$ref" in
            ghcr.io/*/rumbleserver:*|ghcr.io/*/rumbleserver@*) return 0 ;;
        esac
    done < <(docker image inspect --format '{{range .RepoTags}}{{println .}}{{end}}{{range .RepoDigests}}{{println .}}{{end}}' "$id" 2>/dev/null || true)
    return 1
}

_rmbl_image_label() {
    local id="$1"
    local tags
    tags="$(docker image inspect --format '{{range .RepoTags}}{{.}} {{end}}' "$id" 2>/dev/null || true)"
    tags="$(printf '%s' "$tags" | tr '\n' ' ' | awk '{$1=$1; print}')"
    if [ -n "$tags" ]; then
        printf '%s' "$tags"
        return
    fi
    tags="$(docker image inspect --format '{{range .RepoDigests}}{{.}} {{end}}' "$id" 2>/dev/null || true)"
    tags="$(printf '%s' "$tags" | tr '\n' ' ' | awk '{$1=$1; print}')"
    if [ -n "$tags" ]; then
        printf '%s' "$tags"
        return
    fi
    printf '%s' "<none>"
}

_rmbl_id_in_list() {
    local needle="$1"
    local haystack="$2"
    printf '%s\n' "$haystack" | grep -Fxq "$needle"
}

_rmbl_cleanup_unused_images() {
    local used_ids id nid size label rm_out prune_out
    local removed=0 skipped=0 failed=0
    local freed_bytes=0

    used_ids="$(_rmbl_collect_used_image_ids)"

    echo "🧹 Очистка неиспользуемых Docker-образов..."

    while IFS= read -r id; do
        [ -z "$id" ] && continue
        nid="$(_rmbl_norm_id "$id")"
        if ! _rmbl_image_is_rumbleserver "$nid"; then
            continue
        fi
        label="$(_rmbl_image_label "$nid")"
        size="$(docker image inspect --format '{{.Size}}' "$nid" 2>/dev/null || echo 0)"
        [[ "$size" =~ ^[0-9]+$ ]] || size=0
        if _rmbl_id_in_list "$nid" "$used_ids"; then
            echo "   skip  $label  (in use)"
            skipped=$((skipped + 1))
            continue
        fi
        if rm_out="$(docker image rm "$nid" 2>&1)"; then
            echo "   rm    $label  $(_rmbl_human_bytes "$size")  id=${nid:0:12}"
            removed=$((removed + 1))
            freed_bytes=$((freed_bytes + size))
        else
            if printf '%s' "$rm_out" | grep -qiE 'being used|conflict|unable to delete'; then
                echo "   skip  $label  (in use)"
                skipped=$((skipped + 1))
            else
                echo "   warn  не удалось удалить $label: $rm_out"
                failed=$((failed + 1))
            fi
        fi
    done < <((docker image ls --no-trunc --format '{{.ID}}' 2>/dev/null || docker image ls --format '{{.ID}}' 2>/dev/null || true) | awk 'NF && !seen[$0]++')

    if [ "$removed" -eq 0 ]; then
        echo "   неиспользуемых ghcr.io rumbleserver образов нет"
    fi

    echo "🧽 docker image prune -f  (только dangling/untagged, без -a)..."
    if prune_out="$(docker image prune -f 2>&1)"; then
        printf '%s\n' "$prune_out" | sed 's/^/   /'
    else
        echo "   warn  docker image prune -f: $prune_out"
        failed=$((failed + 1))
    fi

    echo "   итог: удалено образов rumbleserver: $removed, пропущено (in use): $skipped, ошибок: $failed"
    echo "   освобождено (сумма Size удалённых rumbleserver-образов): $(_rmbl_human_bytes "$freed_bytes")"
    echo "   плюс место из prune — см. Total reclaimed space выше"
}

_rmbl_maybe_cleanup_images() {
    local detail

    if [ "${SKIP_IMAGE_PRUNE:-}" = "1" ]; then
        echo ""
        echo "⏭️  Очистка образов отключена (SKIP_IMAGE_PRUNE=1)"
        return 0
    fi

    echo ""
    if ! detail="$(_rmbl_wait_stack_running)"; then
        echo "⚠️  Очистка образов пропущена: контейнеры не в состоянии running"
        [ -n "$detail" ] && printf '%s\n' "$detail"
        echo "   Ничего не удалено."
        return 0
    fi

    _rmbl_cleanup_unused_images || {
        echo "⚠️  Очистка образов завершилась с ошибкой — деплой уже успешен, код выхода не меняется"
        return 0
    }
}

echo "⬇️  Подтягиваю образ (VERSION=${VERSION:-stable})..."
VERSION="${VERSION:-stable}" COMPOSE_PROFILES="$COMPOSE_PROFILES" $COMPOSE pull

echo "▶️  Запускаю сервисы..."
VERSION="${VERSION:-stable}" COMPOSE_PROFILES="$COMPOSE_PROFILES" $COMPOSE up -d

echo ""
echo "📊 Статус:"
VERSION="${VERSION:-stable}" COMPOSE_PROFILES="$COMPOSE_PROFILES" $COMPOSE ps

# Cleanup must never fail the deploy: compose up already succeeded.
_rmbl_maybe_cleanup_images || true

echo ""
echo "✅ Готово. Логи: COMPOSE_PROFILES=\"$COMPOSE_PROFILES\" $COMPOSE logs -f web"
