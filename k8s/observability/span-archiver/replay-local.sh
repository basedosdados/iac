#!/usr/bin/env bash
# Baixa os spans gravados em produção (namespace observability, PVC
# jaeger-badger-storage) e sobe um Jaeger local com os dados pra investigar.
# Passe um número de horas (ex: 24) pra baixar só essa janela — bem mais
# rápido que o default (todos os ~3 dias de retenção). De qualquer forma,
# use o lookback da UI do Jaeger local (ex: "Last 24h") pra focar na
# janela exata que importa.
#
# Não para o pod em produção: anexa um container efêmero com o mesmo
# volume montado (GCE PD é ReadWriteOnce, não aceita um segundo pod
# montando o mesmo disco). Ver
# ftwca/investigacoes/iac/jaeger-vira-arquivador-de-spans-2026-11-22.md
# pro contexto completo.
#
# Uso: ./replay-local.sh [horas_atras]
#   Sem argumento: baixa todos os spans*.json presentes no PVC (pode ser
#   ~3 dias de dados, lento). Com argumento (ex: 24): baixa só os arquivos
#   cujo timestamp no nome cai dentro dessa janela, mais o spans.json atual
#   (sempre incluído, tem os dados mais recentes).
set -euo pipefail

HOURS="${1:-}"
NAMESPACE="observability"
DATA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.replay-data"
# Nome único por execução: containers efêmeros não podem ser reiniciados
# nem substituídos — ficam "pendurados" (Completed) no pod pra sempre, e
# reusar o nome faz o patch ser aceito mas o container nunca fica Running.
EPHEMERAL_NAME="badger-replay-$(date +%s)"
OTELCOL_IMAGE="otel/opentelemetry-collector-contrib:0.111.0"
JAEGER_IMAGE="jaegertracing/all-in-one:1.60"
NETWORK="jaeger-replay-net"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT  # só o patch/config temporários, não os dados baixados

# Derruba containers de uma execução anterior ANTES de limpar os arquivos
# baixados — se o otelcol-replay de antes ainda tiver o bind mount ativo
# em cima de .replay-data/spans, o rm abaixo falha em silêncio neste
# ambiente (Docker Desktop + WSL + drive Windows), e a pasta acumula
# arquivos de execuções antigas junto com os novos.
docker rm -f jaeger-local otelcol-replay >/dev/null 2>&1 || true

mkdir -p "$DATA_DIR/spans"
rm -f "$DATA_DIR"/spans/*.json 2>/dev/null || true  # limpa download anterior
REMAINING="$(ls "$DATA_DIR/spans" 2>/dev/null | wc -l)"
if [ "$REMAINING" -ne 0 ]; then
  echo "aviso: $REMAINING arquivo(s) não foram removidos de $DATA_DIR/spans — pode haver algo com o diretório montado" >&2
fi

echo "== achando o pod do jaeger =="
POD="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=jaeger -o jsonpath='{.items[0].metadata.name}')"
if [ -z "$POD" ]; then
  echo "nenhum pod jaeger rodando em $NAMESPACE" >&2
  exit 1
fi
echo "pod: $POD"

echo "== anexando container efêmero (sem parar o pod) =="
cat > "$TMP/ephemeral-patch.json" <<EOF
{
  "spec": {
    "ephemeralContainers": [{
      "name": "$EPHEMERAL_NAME",
      "image": "busybox:1.36",
      "command": ["sh", "-c", "sleep 600"],
      "volumeMounts": [{"name": "badger-storage", "mountPath": "/badger", "readOnly": true}]
    }]
  }
}
EOF
kubectl patch pod "$POD" -n "$NAMESPACE" --subresource=ephemeralcontainers --type=strategic --patch-file="$TMP/ephemeral-patch.json" >/dev/null

echo "== esperando o container efêmero ficar pronto =="
RUNNING=""
for _ in $(seq 1 30); do
  RUNNING="$(kubectl get pod "$POD" -n "$NAMESPACE" -o jsonpath="{.status.ephemeralContainerStatuses[?(@.name=='$EPHEMERAL_NAME')].state.running}")"
  [ -n "$RUNNING" ] && break
  sleep 2
done
if [ -z "$RUNNING" ]; then
  echo "container efêmero não ficou pronto a tempo" >&2
  exit 1
fi

echo "== listando spans*.json no PVC =="
# busybox find não tem -newermt — lista tudo e filtra aqui no host
# comparando o timestamp embutido no nome do arquivo (ISO 8601, ordena
# certo como string): spans-2026-11-23T17-49-09.241.json.
ALL_FILES="$(kubectl exec -n "$NAMESPACE" "$POD" -c "$EPHEMERAL_NAME" -- \
  find /badger -maxdepth 1 -name 'spans*.json' 2>/dev/null)"
if [ -z "$ALL_FILES" ]; then
  echo "nenhum arquivo de spans encontrado em /badger" >&2
  exit 1
fi

if [ -z "$HOURS" ]; then
  FILES="$ALL_FILES"
else
  CUTOFF="$(date -u -d "-${HOURS} hours" +"%Y-%m-%dT%H-%M-%S")"
  FILES=""
  for f in $ALL_FILES; do
    name="$(basename "$f")"
    if [ "$name" = "spans.json" ]; then
      FILES="$FILES $f"  # atual, sempre incluído
      continue
    fi
    # extrai o timestamp do nome: spans-<TS>.<ms>.json -> <TS>
    ts="${name#spans-}"
    ts="${ts%%.*}"
    if [ "$ts" \> "$CUTOFF" ] || [ "$ts" = "$CUTOFF" ]; then
      FILES="$FILES $f"
    fi
  done
  echo "janela de ${HOURS}h (cutoff $CUTOFF): $(echo "$FILES" | wc -w) de $(echo "$ALL_FILES" | wc -l) arquivos"
fi

for f in $FILES; do
  name="$(basename "$f")"
  echo "  baixando $name"
  # --retries: spans.json (o atual) é reescrito em tempo real pelo
  # coletor de produção — um cp concorrente pode dar EOF no meio do
  # tar. Retry resolve na maioria das vezes; se falhar de vez, segue
  # sem esse arquivo (os rotacionados já têm o grosso dos dados).
  if ! kubectl cp "$NAMESPACE/$POD:$f" "$DATA_DIR/spans/$name" -c "$EPHEMERAL_NAME" --retries=3; then
    echo "  falhou (ignorando, provável escrita concorrente): $name"
  fi
done

du -sh "$DATA_DIR/spans"/*.json

echo "== subindo jaeger local + collector de replay =="
docker network rm "$NETWORK" >/dev/null 2>&1 || true
docker network create "$NETWORK" >/dev/null

docker run -d --name jaeger-local --network "$NETWORK" \
  -p 16686:16686 -p 4317:4317 \
  "$JAEGER_IMAGE" \
  --collector.otlp.grpc.max-message-size=33554432 >/dev/null

cat > "$DATA_DIR/replay-config.yaml" <<EOF
receivers:
  otlpjsonfile:
    include: ["/data/*.json"]
    start_at: beginning
    # Default é 1000 bytes — arquivos de rotações próximas no tempo têm o
    # mesmo resource (service.name, cloud.account.id etc.) no início, e o
    # fileconsumer usa esse prefixo como fingerprint pra identificar arquivo
    # único. Com o default, vários arquivos reais colidem no mesmo
    # fingerprint e só UM deles é lido — os outros somem em silêncio (sem
    # erro, sem log, nem aparecem em "Started watching file"). 8192 cobre
    # com folga o ponto real de divergência observado (~byte 1029).
    fingerprint_size: 8192
processors:
  batch:
    # Jaeger local sobe com --collector.otlp.grpc.max-message-size maior
    # (32MiB, default 4MiB) — sem isso o exporter dropa lotes grandes com
    # "ResourceExhausted" em silêncio. Lotes maiores = menos chamadas RPC
    # = replay mais rápido.
    send_batch_size: 5000
    send_batch_max_size: 5000
exporters:
  otlp:
    endpoint: jaeger-local:4317
    tls:
      insecure: true
service:
  pipelines:
    traces:
      receivers: [otlpjsonfile]
      processors: [batch]
      exporters: [otlp]
EOF

sleep 3  # dá tempo do jaeger-local subir antes do receiver mandar os spans
docker run -d --name otelcol-replay --network "$NETWORK" \
  -v "$DATA_DIR/spans:/data:ro" \
  -v "$DATA_DIR/replay-config.yaml:/etc/otel/config.yaml:ro" \
  "$OTELCOL_IMAGE" --config=/etc/otel/config.yaml >/dev/null

echo
echo "pronto. UI em http://localhost:16686 — use o lookback (ex: Last 6h) pra focar na janela que importa"
echo "containers: jaeger-local, otelcol-replay (docker rm -f pra derrubar depois)"
echo "container efêmero no pod de produção fica pendurado até o próximo redeploy — sem custo real"
