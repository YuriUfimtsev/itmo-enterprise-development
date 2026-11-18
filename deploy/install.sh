#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
NS=sports-club
INGRESS_SERVICE_TYPE=${INGRESS_SERVICE_TYPE:-LoadBalancer}

echo "==> Операторы и Ingress"
helm upgrade --install postgres-operator postgres-operator \
  --repo https://opensource.zalando.com/postgres-operator/charts/postgres-operator \
  --version 1.14.0 --namespace postgres-operator --create-namespace --wait
helm upgrade --install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator \
  --version 0.45.1 --namespace strimzi --create-namespace \
  --set watchAnyNamespace=true --wait
helm upgrade --install ingress-nginx ingress-nginx \
  --repo https://kubernetes.github.io/ingress-nginx \
  --version 4.12.1 --namespace ingress-nginx --create-namespace \
  --set controller.replicaCount=2 \
  --set controller.service.type="$INGRESS_SERVICE_TYPE"
kubectl -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=300s

if ! kubectl get apiservice v1beta1.metrics.k8s.io >/dev/null 2>&1; then
  echo "==> metrics-server (нужен для HPA)"
  helm upgrade --install metrics-server metrics-server \
    --repo https://kubernetes-sigs.github.io/metrics-server/ \
    --version 3.12.2 --namespace kube-system \
    --set 'args={--kubelet-insecure-tls}' --wait
fi

echo "==> PostgreSQL и Kafka"
kubectl apply -f k8s/namespace.yaml
if ! kubectl -n "$NS" get secret jwt-secret >/dev/null 2>&1; then
  kubectl -n "$NS" create secret generic jwt-secret --from-literal=secret="$(openssl rand -base64 48)"
fi
kubectl apply -f k8s/infra/
kubectl -n "$NS" wait postgresql/sports-pg --for=jsonpath='{.status.PostgresClusterStatus}'=Running --timeout=900s
kubectl -n "$NS" wait kafka/kafka --for=condition=Ready --timeout=900s

echo "==> Микросервисы"
kubectl apply -k k8s/app/
for d in auth-service rateplan-service member-service gateway; do
  kubectl -n "$NS" rollout status "deployment/$d" --timeout=600s
done

echo "Готово. Адрес приложения — внешний адрес сервиса ingress-nginx-controller:"
kubectl -n ingress-nginx get service ingress-nginx-controller
