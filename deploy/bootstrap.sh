#!/usr/bin/env bash
set -Eeuo pipefail

commit=$1
domain=$2
email=$3
environment=$4
public_ip=$5
source_url="https://raw.githubusercontent.com/Rafael-Andromeda/PRAK-PROGWEB/$commit"
image=rafaelandromeda/kindnesia:1.0.0
cd /opt/kindnesia
scratch=$(mktemp -d)
lab_group=$(id -gn ec2-user)
chgrp "$lab_group" "$scratch"
chmod 0710 "$scratch"
trap 'rm -rf "$scratch"' EXIT

download() {
  curl --fail --silent --show-error --location --retry 4 "$1" -o "$2"
}

as_ec2() {
  runuser -u ec2-user -- env HOME=/home/ec2-user PATH=/usr/local/bin:/usr/bin:/bin "$@"
}

kube() {
  as_ec2 minikube -p kindnesia kubectl -- "$@"
}

echo 'Menyiapkan Docker, Minikube, dan Helm.'
dnf install -y docker openssl bind-utils
systemctl enable --now docker
usermod -aG docker ec2-user

if ! command -v minikube >/dev/null; then
  download https://github.com/kubernetes/minikube/releases/download/v1.38.1/minikube-linux-amd64 "$scratch/minikube"
  install -m 0755 "$scratch/minikube" /usr/local/bin/minikube
fi
if ! command -v helm >/dev/null; then
  download https://get.helm.sh/helm-v3.19.0-linux-amd64.tar.gz "$scratch/helm.tar.gz"
  tar -xzf "$scratch/helm.tar.gz" -C "$scratch" linux-amd64/helm
  install -m 0755 "$scratch/linux-amd64/helm" /usr/local/bin/helm
fi

echo 'Memeriksa image Kindnesia.'
docker pull "$image"
docker run --rm --entrypoint sh "$image" -ec '
  test -f /var/www/html/index.php && test -f /var/www/html/config.php ||
    { echo "Image tidak memiliki aplikasi PHP di /var/www/html." >&2; exit 1; }
  php -r "exit(extension_loaded(\"mysqli\") ? 0 : 1);" ||
    { echo "Ekstensi mysqli tidak tersedia di image." >&2; exit 1; }
'

as_ec2 minikube start -p kindnesia --driver=docker --cpus=2 --memory=2600   --ports=0.0.0.0:80:30080,0.0.0.0:443:30443

for file in app.yaml https.yaml traefik-values.yaml config.php; do
  download "$source_url/deploy/k8s/$file" "$file"
done
download "$source_url/database/kindnesia.sql" "$scratch/01-kindnesia.sql"
cat >"$scratch/02-public-demo.sql" <<'SQL'
USE kindnesia;
UPDATE donatur SET password = 'disabled-for-public-demo';
UPDATE pengelola SET password = 'disabled-for-public-demo';
UPDATE kampanye SET deadline = DATE_ADD(CURRENT_DATE, INTERVAL 30 DAY)
  WHERE deadline <= CURRENT_DATE;
SQL

echo 'Menyiapkan MySQL dan Kindnesia.'
kube create namespace kindnesia --dry-run=client -o yaml | kube apply -f -
if [[ -z $(kube -n kindnesia get secret database --ignore-not-found -o name) ]]; then
  (
    umask 077
    printf '%s' "$(openssl rand -hex 24)" >"$scratch/password"
    printf '%s' "$(openssl rand -hex 32)" >"$scratch/root-password"
  )
  chgrp "$lab_group" "$scratch/password" "$scratch/root-password"
  chmod 0640 "$scratch/password" "$scratch/root-password"
  kube -n kindnesia create secret generic database \
    --from-file=password="$scratch/password" --from-file=root-password="$scratch/root-password"
  rm -f "$scratch/password" "$scratch/root-password"
fi
chmod 0644 "$scratch/01-kindnesia.sql" "$scratch/02-public-demo.sql" config.php
kube -n kindnesia create configmap mysql-seed --dry-run=client -o yaml \
  --from-file="$scratch/01-kindnesia.sql" --from-file="$scratch/02-public-demo.sql" | kube apply -f -
kube -n kindnesia create configmap kindnesia-config --dry-run=client -o yaml \
  --from-file=config.php | kube apply -f -
kube apply -f app.yaml
config_hash=$(sha256sum config.php | cut -d ' ' -f 1)
kube -n kindnesia patch deployment kindnesia --type merge \
  -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"kindnesia/config-sha256\":\"$config_hash\"}}}}}"
kube -n kindnesia rollout status deployment/mysql --timeout=8m
kube -n kindnesia rollout status deployment/kindnesia --timeout=5m
kube -n kindnesia exec deployment/kindnesia -- php -r \
  'require "/var/www/html/config.php"; getDB()->query("SELECT 1 FROM kampanye LIMIT 1");'

echo 'Memasang Traefik dan cert-manager.'
install -m 0644 traefik-values.yaml /home/ec2-user/kindnesia-traefik-values.yaml
cd /home/ec2-user
as_ec2 helm repo add traefik https://traefik.github.io/charts --force-update
as_ec2 helm upgrade --install traefik traefik/traefik --version 39.0.0 \
  --namespace traefik --create-namespace -f kindnesia-traefik-values.yaml --wait --timeout 5m
as_ec2 helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version v1.20.4 --namespace cert-manager --create-namespace \
  --set crds.enabled=true --wait --timeout 5m
cd /opt/kindnesia

echo "Menunggu record A $domain mengarah ke $public_ip."
while [[ $(dig +time=3 +tries=1 @1.1.1.1 +short "$domain" A | awk '/^[0-9]+\./' | sort -u) != "$public_ip" ]]; do
  sleep 30
done

acme_server=https://acme-v02.api.letsencrypt.org/directory
if [[ "$environment" == staging ]]; then
  acme_server=https://acme-staging-v02.api.letsencrypt.org/directory
fi
echo "Mengajukan sertifikat $environment untuk $domain."
sed -e "s|__DOMAIN__|$domain|g" -e "s|__EMAIL__|$email|g" \
  -e "s|__ACME_SERVER__|$acme_server|g" -e "s|__ACME_ENV__|$environment|g" https.yaml | kube apply -f -
certificate="certificate/kindnesia-tls-$environment"
for (( attempt=0; attempt<30; attempt++ )); do
  if kube -n kindnesia get "$certificate" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
kube -n kindnesia wait --for=condition=Ready "$certificate" --timeout=10m

tls_flags=()
if [[ "$environment" == staging ]]; then
  tls_flags+=(--insecure)
fi
curl --fail --silent --show-error --retry 10 --retry-all-errors --max-time 15 \
  "${tls_flags[@]}" --resolve "$domain:443:127.0.0.1" "https://$domain/index.php" -o /dev/null
echo "Kindnesia tersedia di https://$domain/"
