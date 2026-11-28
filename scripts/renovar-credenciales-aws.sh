#!/usr/bin/env bash
# Sube las credenciales de AWS Academy (duran ~4 h, sin OIDC) como secrets del repo
# y renueva el entorno de las Lambdas health-checker desplegadas (ver al final).
# Uso: ./scripts/renovar-credenciales-aws.sh [--repo owner/nombre] [--profile perfil] [--dry-run]
# Requiere aws v2 y gh con sesión iniciada (con --dry-run alcanza con aws).

set -euo pipefail

REPO=""
PROFILE="default"
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="${2:?falta el valor de --repo}"; shift 2 ;;
    --profile) PROFILE="${2:?falta el valor de --profile}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) sed -n '2,5p' "$0"; exit 0 ;;
    *) echo "Argumento desconocido: $1" >&2; exit 1 ;;
  esac
done

REQUIRED=(aws)
[[ "$DRY_RUN" == true ]] || REQUIRED+=(gh)

for cmd in "${REQUIRED[@]}"; do
  command -v "$cmd" >/dev/null || { echo "Falta el comando: $cmd" >&2; exit 1; }
done

get() { aws configure get "$1" --profile "$PROFILE" 2>/dev/null || true; }

ACCESS_KEY_ID="$(get aws_access_key_id)"
SECRET_ACCESS_KEY="$(get aws_secret_access_key)"
SESSION_TOKEN="$(get aws_session_token)"

for pair in "aws_access_key_id:$ACCESS_KEY_ID" "aws_secret_access_key:$SECRET_ACCESS_KEY" "aws_session_token:$SESSION_TOKEN"; do
  if [[ -z "${pair#*:}" ]]; then
    echo "No se encontró ${pair%%:*} en el perfil '$PROFILE' de ~/.aws/credentials" >&2
    exit 1
  fi
done

# No se suben credenciales vencidas: se comprueba antes de tocar GitHub
if ! ACCOUNT="$(AWS_PROFILE="$PROFILE" aws sts get-caller-identity --query Account --output text 2>/dev/null)"; then
  echo "Las credenciales del perfil '$PROFILE' no son válidas o están vencidas. Renovarlas en el lab de Academy." >&2
  exit 1
fi

echo "Credenciales válidas (cuenta $ACCOUNT)."

# Lambdas health-checker desplegadas: se renuevan al final (ver renovar_lambda)
LAMBDAS="$(AWS_PROFILE="$PROFILE" aws lambda list-functions   --query "Functions[?ends_with(FunctionName, '-health-checker')].FunctionName" --output text)"

if [[ "$DRY_RUN" == true ]]; then
  echo "[dry-run] Se actualizarían: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN"
  echo "[dry-run] Se renovarían las Lambdas: ${LAMBDAS:-ninguna desplegada}"
  exit 0
fi

STATE_BUCKET="tero-tfstate"
if ! AWS_PROFILE="$PROFILE" aws s3api head-bucket --bucket "$STATE_BUCKET" >/dev/null 2>&1; then
  echo "Estas credenciales (cuenta $ACCOUNT) no son de la cuenta compartida: no acceden al bucket $STATE_BUCKET. No se subió nada." >&2
  exit 1
fi

if [[ -z "$REPO" ]]; then
  REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
fi
echo "Repositorio: $REPO"

# El valor entra por stdin: no queda en la línea de comandos ni en el historial
set_secret() {
  printf '%s' "$2" | gh secret set "$1" --repo "$REPO"
}

set_secret AWS_ACCESS_KEY_ID "$ACCESS_KEY_ID"
set_secret AWS_SECRET_ACCESS_KEY "$SECRET_ACCESS_KEY"
set_secret AWS_SESSION_TOKEN "$SESSION_TOKEN"

echo "Listo: secrets actualizados en $REPO. Vencen en unas 4 horas."

# Con cada sesión nueva de Academy dejan de valer las credenciales viejas del LabRole. Una Lambda
# que reusa el entorno de la sesión anterior sigue corriendo pero no puede escribir su log, y sin log
# no llegan las métricas Tero/Availability (EMF). Cambiar la configuración fuerza un entorno nuevo:
# se sube el timeout 1 segundo y se vuelve al valor original, así Terraform no ve diferencias.
renovar_lambda() {
  local nombre="$1" timeout
  timeout="$(aws lambda get-function-configuration --function-name "$nombre" --query Timeout --output text)"
  aws lambda update-function-configuration --function-name "$nombre" --timeout $((timeout + 1)) >/dev/null
  # Aunque la espera falle, se intenta volver al timeout original
  aws lambda wait function-updated --function-name "$nombre" || true
  if ! aws lambda update-function-configuration --function-name "$nombre" --timeout "$timeout" >/dev/null ||
    ! aws lambda wait function-updated --function-name "$nombre"; then
    echo "La Lambda $nombre puede haber quedado con timeout $((timeout + 1)) en vez de $timeout: el próximo apply de Terraform lo corrige." >&2
    return 1
  fi
  echo "Lambda $nombre renovada con las credenciales de esta sesión."
}

export AWS_PROFILE="$PROFILE"
for nombre in $LAMBDAS; do
  renovar_lambda "$nombre"
done
