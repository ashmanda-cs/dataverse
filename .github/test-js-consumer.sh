#!/usr/bin/env bash
# Used by the consumer pilot on a fresh GitHub-hosted Ubuntu runner.
set -euo pipefail
root="$PWD"
suite=${1:?expected sdk or spa}
case "$suite" in
  sdk)
    cd sdk
    npm ci
    cd test/environment
    compose=(docker compose -f docker-compose.yml)
    app=test_dataverse
    bootstrap=test_dataverse_bootstrap
    ;;
  spa)
    cd spa
    npm run build --workspace packages/design-system
    cd dev-env
    cp .env.example .env
    # Fetch the historical Keycloak Dockerfile's pinned dependencies outside BuildKit
    # so transient Maven Central responses can be retried before the image build.
    keycloak_dockerfile=keycloak/Dockerfile
    jdbc_version=23.8.0.25.04
    grep -Fxq "ARG ORACLE_JDBC_VERSION=$jdbc_version" "$keycloak_dockerfile"
    maven_central=https://repo.maven.apache.org/maven2/com/oracle/database
    curl --fail --silent --show-error --retry 5 --max-time 60 \
      --output keycloak/ojdbc11.jar "$maven_central/jdbc/ojdbc11/$jdbc_version/ojdbc11-$jdbc_version.jar"
    curl --fail --silent --show-error --retry 5 --max-time 60 \
      --output keycloak/orai18n.jar "$maven_central/nls/orai18n/$jdbc_version/orai18n-$jdbc_version.jar"
    sha256sum --check <<'CHECKSUMS'
756663c916f64e94659c197768f5c7a29706bc0fd4274dfdf88f474885516d06  keycloak/ojdbc11.jar
6d2b69f7409bb93ac9bd7b213db73e5644eb5f796dba1523f008148f23835769  keycloak/orai18n.jar
CHECKSUMS
    sed -i -E 's@^ADD (--chown=keycloak:keycloak) https://repo1\.maven\.org/[^ ]+ (/opt/keycloak/providers/(ojdbc11|orai18n)\.jar)$@COPY \1 \3.jar \2@' "$keycloak_dockerfile"
    grep -Fxq 'COPY --chown=keycloak:keycloak ojdbc11.jar /opt/keycloak/providers/ojdbc11.jar' "$keycloak_dockerfile"
    grep -Fxq 'COPY --chown=keycloak:keycloak orai18n.jar /opt/keycloak/providers/orai18n.jar' "$keycloak_dockerfile"
    export DATAVERSE_IMAGE_TAG=unstable DATAVERSE_BOOTSTRAP_TIMEOUT=10m
    echo '127.0.0.1 s3.localhost' | sudo tee -a /etc/hosts
    # Reuse the Linux node_modules installed with the SPA lockfile on this runner.
    # The development server uses the same source mounts and Vite config as upstream.
    cat > "$RUNNER_TEMP/spa-override.yml" <<'YAML'
services:
  dev_frontend:
    build: !reset null
    image: node:22-bookworm
    working_dir: /usr/src/app
    command: npm start
    volumes:
      - ../node_modules:/usr/src/app/node_modules
YAML
    compose=(docker compose -f docker-compose-dev.yml -f "$RUNNER_TEMP/spa-override.yml")
    app=dev_dataverse
    bootstrap=dev_dataverse_bootstrap
    ;;
  *) echo "Unknown consumer $suite" >&2; exit 2 ;;
esac

# Keep the SDK's test data and changed server settings out of the SPA run.
# Capture logs before releasing ports, including on bootstrap or test failure.
fixture_dir="$PWD"
finish() {
  cd "$fixture_dir"
  "${compose[@]}" logs --no-color --timestamps > "$root/evidence/$suite-containers.log" 2>&1 || true
  "${compose[@]}" down --volumes --remove-orphans
}
trap finish EXIT
"${compose[@]}" up -d --build --pull missing
for container in "$app" "$bootstrap"; do
  key=app
  if [[ "$container" == "$bootstrap" ]]; then key=configbaker; fi
  image=$(docker inspect --format '{{.Image}}' "$container")
  grep -Fxq "${key}_image_id=$image" "$root/evidence/build-info.txt" || {
    echo "Unexpected image for $container: $image" >&2
    exit 1
  }
done
# bootstrap.sh is a one-shot service. docker wait prints the container exit code.
exit_code=$(timeout 10m docker wait "$bootstrap")
[[ "$exit_code" == 0 ]]
docker logs "$bootstrap" > "$root/evidence/$suite-bootstrap.log" 2>&1
grep -Fq 'your instance has been configured' "$root/evidence/$suite-bootstrap.log"

cd "$root/$suite"
if [[ "$suite" == sdk ]]; then
  SKIP_CONTAINERS=true npm run test:integration -- --json --outputFile="$root/evidence/sdk-results.json"
else
  npm run test:e2e -- --config video=true,screenshotOnRunFailure=true
fi
