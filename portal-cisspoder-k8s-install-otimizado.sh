#!/bin/sh
# Portal CISSPoder - instalador otimizado comunitario V1.0 (nao homologado)
set -eu
RAM_TOTAL_MINIMA_GIB=${RAM_TOTAL_MINIMA_GIB:-16}
DISCO_TOTAL_MINIMO_GB=${DISCO_TOTAL_MINIMO_GB:-250}
CPU_MINIMA=${CPU_MINIMA:-4}
VALIDAR_REQUISITOS=${VALIDAR_REQUISITOS:-true}
SOMENTE_VALIDAR=${SOMENTE_VALIDAR:-false}
TIMEOUT_VALIDACAO=${TIMEOUT_VALIDACAO:-300}
K3S_VERSION=${K3S_VERSION:-v1.30.1+k3s1}
PORTAL_ENV=${PORTAL_ENV:-prod}
PORTAL_INSTALL_VERSION=${PORTAL_INSTALL_VERSION:-1.1.10}
DNS_PROVIDER_INSTALL_VERSION=${DNS_PROVIDER_INSTALL_VERSION:-1.0.1}
PORTAL_MONITORING_INSTALL_VERSION=${PORTAL_MONITORING_INSTALL_VERSION:-0.1.1}
HELM_PROTOCOL=${HELM_PROTOCOL:-oci://}
HELM_REGISTRY=${HELM_REGISTRY:-ocir.sa-saopaulo-1.oci.oraclecloud.com}
HELM_CONTEXT=${HELM_CONTEXT:-/gr31qsz5rdso/helm}
HELM_PORTAL=${HELM_PORTAL:-/portal-cisspoder-k8s}
HELM_DNS_PROVIDER=${HELM_DNS_PROVIDER:-/ciss-dns-provider}
HELM_PORTAL_MONITORING=${HELM_PORTAL_MONITORING:-/portal-cisspoder-monitoring}
USES_LETS_ENCRYPT=${USES_LETS_ENCRYPT:-true}
PORTAL_NAMESPACE=${PORTAL_NAMESPACE:-}
PORTAL_DNS=${PORTAL_DNS:-}
LOG_FILE=${LOG_FILE:-/var/log/portal-cisspoder-install.log}
log() { printf '%s\n' "$*"; if [ "${LOG_ATIVO:-false}" = true ]; then printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG_FILE"; fi; }
fail() { log "[ERRO] $*"; exit 1; }
for n in "$RAM_TOTAL_MINIMA_GIB" "$DISCO_TOTAL_MINIMO_GB" "$CPU_MINIMA" "$TIMEOUT_VALIDACAO"; do
 case "$n" in ''|*[!0-9]*) fail 'Parametro numerico invalido';; esac
 [ "$n" -gt 0 ] || fail 'Parametro deve ser positivo'
done
for b in "$VALIDAR_REQUISITOS" "$SOMENTE_VALIDAR" "$USES_LETS_ENCRYPT"; do case "$b" in true|false) :;; *) fail 'Parametro booleano invalido';; esac; done
validar_requisitos() {
 falha=0; revisar=0
 log '=== AUDITORIA DE REQUISITOS ==='
 ram=$(awk '/^MemTotal:/ {printf "%.0f",$2*1024}' /proc/meminfo)
 livre=$(awk '/^MemAvailable:/ {printf "%.2f",$2/1048576}' /proc/meminfo)
 cpu=$(nproc)
 log "RAM reconhecida: $(awk -v x="$ram" 'BEGIN{printf "%.2f GiB",x/1073741824}'); disponivel: $livre GiB"
 if awk -v x="$ram" -v m="$RAM_TOTAL_MINIMA_GIB" 'BEGIN{exit !(x>=m*1073741824)}'; then log '[OK] RAM'; else log '[REVISAO] RAM reconhecida abaixo do minimo; verificar capacidade instalada e reserva de hardware'; revisar=1; fi
 log "CPUs logicas disponiveis: $cpu (confirmar nucleos conforme manual)"
 if [ "$cpu" -lt "$CPU_MINIMA" ]; then falha=1; log '[REPROVADO] CPU'; fi
 alvo=/var/lib/rancher/k3s
 while [ ! -d "$alvo" ]; do alvo=$(dirname "$alvo"); done
 disco=$(df -B1 -P "$alvo" | awk 'NR==2{print $2}')
 disp=$(df -B1 -P "$alvo" | awk 'NR==2{print $4}')
 log "Filesystem de dados K3s: $alvo; total=$disco bytes; disponivel=$disp bytes"
 lsblk -b -o NAME,TYPE,SIZE,MOUNTPOINT || true
 if awk -v x="$disco" -v m="$DISCO_TOTAL_MINIMO_GB" 'BEGIN{exit !(x>=m*1000000000)}'; then log '[OK] Capacidade do filesystem'; else log '[REVISAO] Filesystem abaixo da capacidade nominal; verificar disco fisico, LVM e destino dos volumes'; revisar=1; fi
 if [ "$disp" -eq 0 ]; then falha=1; log '[REPROVADO] Sem espaco disponivel'; fi
 ID=; VERSION_ID=; PRETTY_NAME=; . /etc/os-release
 log "Sistema: $PRETTY_NAME; kernel: $(uname -r)"
 if [ "$ID" != ubuntu ]; then falha=1; log '[REPROVADO] Sistema diferente de Ubuntu'; elif [ "$VERSION_ID" != 22.04 ]; then revisar=1; log '[REVISAO] Ubuntu diferente do 22.04 LTS indicado no manual'; fi
 if [ -r /sys/module/apparmor/parameters/enabled ]; then log "AppArmor: $(cat /sys/module/apparmor/parameters/enabled)"; fi
 if [ "$(id -u)" -ne 0 ]; then log '[AVISO] Instalacao exige root/sudo'; fi
 [ "$falha" -eq 0 ] || return 1
 if [ "$revisar" -eq 1 ]; then log '[PENDENTE] Confirmacao manual de requisitos necessaria'; return 2; fi
 log '[OK] Capacidade verificada; disponibilidade operacional deve ser avaliada separadamente'
}
if [ "$SOMENTE_VALIDAR" = true ]; then validar_requisitos; exit $?; fi
[ "$(id -u)" -eq 0 ] || fail 'Execute como root/sudo'
[ -n "$PORTAL_NAMESPACE" ] || fail 'Informe PORTAL_NAMESPACE'
case "$PORTAL_NAMESPACE" in *[!a-z0-9-]*|-*|*-) fail 'Namespace invalido';; esac
[ "${#PORTAL_NAMESPACE}" -le 63 ] || fail 'Namespace muito longo'
[ -n "$PORTAL_DNS" ] || [ "$USES_LETS_ENCRYPT" = true ] || fail 'Informe PORTAL_DNS'
umask 077
touch "$LOG_FILE"; LOG_ATIVO=true
if [ "$VALIDAR_REQUISITOS" = true ]; then validar_requisitos || fail 'Auditoria nao aprovada; revise os requisitos'; else log '[AVISO] Auditoria de capacidade dispensada pelo operador'; fi
TMP=$(mktemp -d); LOGIN=false
cleanup() { rc=$?; trap - 0; stty echo 2>/dev/null || true; if [ "$LOGIN" = true ]; then helm registry logout "$HELM_REGISTRY" || true; fi; rm -rf "$TMP"; if [ "$rc" -ne 0 ]; then log "Instalacao interrompida (codigo $rc)"; fi; exit "$rc"; }
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM
run() { log "Etapa: $1"; shift; if "$@" > "$TMP/etapa.log" 2>&1; then cat "$TMP/etapa.log"; cat "$TMP/etapa.log" >> "$LOG_FILE"; else cat "$TMP/etapa.log"; cat "$TMP/etapa.log" >> "$LOG_FILE"; fail 'Falha na etapa'; fi; }
# Nao alterar perfis AppArmor automaticamente. Evidencias para manutencao.
diagnostico_apparmor() { log 'Diagnostico AppArmor (registros recentes; correlacionar com a falha atual)'; journalctl -k --since '-15 min' --no-pager 2>/dev/null | grep 'apparmor="DENIED"' | grep -Ei 'nginx|gosu|postgres|cri-containerd' | tail -30 | tee -a "$LOG_FILE" || true; }
run 'Atualizar pacotes' apt-get update
run 'Dependencias' apt-get install -y ca-certificates curl
if command -v k3s >/dev/null 2>&1; then log 'K3s existente: preservado'; k3s --version; else
 run 'Baixar instalador K3s' curl -4 -fsSL https://get.k3s.io -o "$TMP/k3s.sh"
 run 'Instalar K3s' env INSTALL_K3S_VERSION="$K3S_VERSION" INSTALL_K3S_EXEC='--disable traefik' sh "$TMP/k3s.sh"
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
if ! grep -q '^KUBECONFIG=' /etc/environment; then printf '%s\n' 'KUBECONFIG="/etc/rancher/k3s/k3s.yaml"' >> /etc/environment; fi
limite=$(( $(date +%s) + TIMEOUT_VALIDACAO ))
until kubectl --request-timeout=5s get --raw=/readyz >/dev/null 2>&1; do [ "$(date +%s)" -lt "$limite" ] || fail 'K3s indisponivel'; sleep 5; done
run 'Nos Ready' kubectl wait --for=condition=Ready nodes --all --timeout="${TIMEOUT_VALIDACAO}s"
if command -v helm >/dev/null 2>&1; then log 'Helm existente: preservado'; helm version --short; else
 run 'Baixar Helm' curl -4 -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 -o "$TMP/helm.sh"
 run 'Instalar Helm' env DESIRED_VERSION=v3.19.0 bash "$TMP/helm.sh"
fi
# Evitar upgrades involuntarios de componentes compartilhados.
if ! helm status ingress-nginx -n ingress-nginx >/dev/null 2>&1; then
 run 'Repositorio NGINX' helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
 run 'Atualizar repositorios' helm repo update
 run 'Instalar NGINX' helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx --namespace ingress-nginx --create-namespace --version 4.13.2 --set controller.kind=DaemonSet --set controller.hostPort.enabled=true --set controller.autoscaling.minReplicas=3 --set controller.daemonset.useHostPort=true --set controller.service.type=ClusterIP --set controller.containerPort.http=80 --set controller.containerPort.https=443 --set controller.enableAnnotationValidations=true --set controller.allowSnippetAnnotations=true --set controller.extraArgs.metrics-per-host=false --set controller.config.annotations-risk-level=Critical --set controller.config.proxy-body-size=5m
fi
if ! kubectl rollout status daemonset/ingress-nginx-controller -n ingress-nginx --timeout="${TIMEOUT_VALIDACAO}s"; then diagnostico_apparmor; fail 'NGINX indisponivel; encaminhar para manutencao'; fi
limite=$(( $(date +%s) + TIMEOUT_VALIDACAO ))
while :; do
 ep=$(kubectl get endpoints ingress-nginx-controller-admission -n ingress-nginx -o jsonpath='{.subsets[*].addresses[*].ip}')
 [ -z "$ep" ] || break
 [ "$(date +%s)" -lt "$limite" ] || { diagnostico_apparmor; fail 'Admission sem endpoints'; }; sleep 5
done
log '[OK] NGINX e endpoints admission'
[ -t 0 ] || fail 'Login requer terminal interativo'
while :; do
 printf 'Usuario do Registry: '; IFS= read -r REGISTRY_USER
 printf 'Senha do Registry: '; stty -echo; IFS= read -r REGISTRY_PASS; stty echo; printf '\n'
 if printf '%s\n' "$REGISTRY_PASS" | helm registry login "$HELM_REGISTRY" --username "$REGISTRY_USER" --password-stdin; then LOGIN=true; unset REGISTRY_PASS; break; fi
 unset REGISTRY_PASS; log 'Falha no login; tente novamente'
done
if [ -n "$PORTAL_DNS" ]; then USES_LETS_ENCRYPT=false; else
 if ! helm status cert-manager -n cert-manager >/dev/null 2>&1; then
  run 'Chave Cert-Manager' curl -fsSL https://cert-manager.io/public-keys/cert-manager-keyring-2021-09-20-1020CF3C033D4F35BAE1C19E1226061C665DF13E.gpg -o "$TMP/cert.gpg"
  printf 'extraArgs:\n  - --dns01-recursive-nameservers-only\n  - --dns01-recursive-nameservers=1.1.1.1:53,8.8.8.8:53\n' > "$TMP/cert.yaml"
  run 'Cert-Manager' helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.18.2 --namespace cert-manager --create-namespace --verify --keyring "$TMP/cert.gpg" --set crds.enabled=true --set config.featureGates.ACMEHTTP01IngressPathTypeExact=false -f "$TMP/cert.yaml" --wait --timeout "${TIMEOUT_VALIDACAO}s"
 fi
 for d in cert-manager cert-manager-webhook cert-manager-cainjector; do run "Validar $d" kubectl rollout status "deployment/$d" -n cert-manager --timeout="${TIMEOUT_VALIDACAO}s"; done
 if ! helm status ciss-dns-provider -n cert-manager >/dev/null 2>&1; then run 'DNS Provider' helm upgrade --install ciss-dns-provider "${HELM_PROTOCOL}${HELM_REGISTRY}${HELM_CONTEXT}${HELM_DNS_PROVIDER}" --version "$DNS_PROVIDER_INSTALL_VERSION" --namespace cert-manager --wait --timeout "${TIMEOUT_VALIDACAO}s"; fi
fi
if helm status portal-cisspoder -n "$PORTAL_NAMESPACE" >/dev/null 2>&1; then fail 'Release Portal existente: revisar antes de atualizar'; fi
set -- --set config.ambiente="$PORTAL_ENV" --set config.dataciss=false --set config.fssType= --set config.server.usesLetsEncrypt="$USES_LETS_ENCRYPT"
if [ -n "$PORTAL_DNS" ]; then set -- "$@" --set-string config.server.host="$PORTAL_DNS" --set-string config.server.secretName="$PORTAL_NAMESPACE-certificate-secret"; fi
run 'Portal CISSPoder' helm upgrade --install portal-cisspoder "${HELM_PROTOCOL}${HELM_REGISTRY}${HELM_CONTEXT}${HELM_PORTAL}" --version "$PORTAL_INSTALL_VERSION" --namespace "$PORTAL_NAMESPACE" --create-namespace "$@"
limite=$(( $(date +%s) + TIMEOUT_VALIDACAO ))
until kubectl --request-timeout=10s exec -n "$PORTAL_NAMESPACE" deployment/central-apps-client-postgres-deployment -- pg_isready -h 127.0.0.1 -p 5432; do
 [ "$(date +%s)" -lt "$limite" ] || { diagnostico_apparmor; fail 'PostgreSQL nao aceita conexoes'; }; sleep 5
done
log '[OK] PostgreSQL aceita conexoes'
NODE_IP=$(kubectl get node "$(hostname)" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' | awk '{print $1}')
[ -n "$NODE_IP" ] || fail 'IP do no nao identificado'
# Nao reduzir verificacao TLS automaticamente.
HTTP_CODE=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 --cacert /var/lib/rancher/k3s/agent/server-ca.crt "https://${NODE_IP}:10250/metrics/cadvisor") || fail 'Falha de conexao/TLS do kubelet; revisar certificado'
case "$HTTP_CODE" in 200|401|403) :;; *) fail "Kubelet HTTP $HTTP_CODE";; esac
if ! helm status portal-cisspoder-monitoring -n monitoring >/dev/null 2>&1; then
 run 'Monitoring' helm upgrade --install portal-cisspoder-monitoring "${HELM_PROTOCOL}${HELM_REGISTRY}${HELM_CONTEXT}${HELM_PORTAL_MONITORING}" --version "$PORTAL_MONITORING_INSTALL_VERSION" --namespace monitoring --create-namespace --wait --timeout "${TIMEOUT_VALIDACAO}s" --set vector.kubeletInsecureSkipVerify=false
fi
run 'Labels Monitoring' kubectl label namespace monitoring app.kubernetes.io/stack=true app.kubernetes.io/metrics=victoriametrics app.kubernetes.io/logs=victorialogs app.kubernetes.io/collector=vector app.kubernetes.io/kube-state-metrics=true --overwrite
run 'Validar instalador Portal' kubectl rollout status deployment/instalador-portal-cisspoder-deployment -n "$PORTAL_NAMESPACE" --timeout="${TIMEOUT_VALIDACAO}s"
run 'Pods Portal' kubectl get pods -n "$PORTAL_NAMESPACE" -o wide
run 'Pods Monitoring' kubectl get pods -n monitoring -o wide
run 'Releases' helm list -A
log 'Etapas executadas. Validar todos os pods, acesso web e configuracao funcional antes de liberar o ambiente.'
log "Log: $LOG_FILE"
