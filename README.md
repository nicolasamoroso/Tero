# Tero

Tero es una tienda en línea basada en microservicios. Permite explorar un catálogo de productos por categoría, gestionar un carrito de compras, realizar el checkout y consultar órdenes. Incluye un panel de administración para gestionar productos y ver órdenes.

Este repositorio es el obligatorio del Certificado en DevOps (ORT): la aplicación vino dada y el trabajo es contenerizarla, desplegarla en AWS con Terraform, automatizar su ciclo de vida con pipelines de CI/CD con controles de calidad y seguridad, y darle observabilidad.

> Los nombres técnicos (servicios `catalog`, `carts`, `orders`, `checkout`, variables `RETAIL_*`, usuario de base de datos `retail_user`) se mantienen tal como los dejó el equipo de desarrollo original.

## Índice

1. [Arquitectura](#arquitectura)
2. [Correr local](#correr-local)
3. [Tests](#tests)
4. [Despliegue en AWS](#despliegue-en-aws)
5. [Pipelines de CI/CD](#pipelines-de-cicd)
6. [Observabilidad](#observabilidad)
7. [Operación: rollback, credenciales y secretos](#operación-rollback-credenciales-y-secretos)
8. [Variables y secrets](#variables-y-secrets)
9. [Limitaciones de AWS Academy](#limitaciones-de-aws-academy)
10. [La aplicación](#la-aplicación)
11. [Estructura del repositorio](#estructura-del-repositorio)
12. [Uso de IA generativa](#uso-de-ia-generativa)

Documentación complementaria: [diagramas](docs/diagramas.md), [decisiones de diseño (ADR)](docs/adr/README.md), [runbooks](docs/runbooks/) y [prueba de carga](docs/pruebas-de-carga.md).

## Arquitectura

Todo corre en AWS (`us-east-1`), en una cuenta de AWS Academy, con tres ambientes iguales en forma: `dev`, `test` y `prod`.

| Pieza | Cómo está resuelta |
|--|--|
| Contenedores | Los 6 servicios en **ECS Fargate** (un servicio de ECS por microservicio), con deployment circuit breaker y rollback automático ([ADR 0004](docs/adr/0004-ecs-fargate-en-lugar-de-eks.md), [ADR 0009](docs/adr/0009-tag-de-imagen-igual-al-sha-y-rollback.md)) |
| Entrada | ALB público: la tienda en el puerto 80 y el panel de admin en el 8081, solo desde una IP permitida ([ADR 0003](docs/adr/0003-alb-solo-http.md)) |
| Comunicación entre servicios | Un ALB interno con un puerto por servicio (catalog 8082, carts 8083, orders 8084, checkout 8085), porque Academy no permite Cloud Map ni Service Connect |
| Datos | RDS PostgreSQL 16 (`orders`, `catalogdb`, `cartdb`) y ElastiCache Redis, en subnets privadas ([ADR 0002](docs/adr/0002-servicios-administrados-para-datos.md)) |
| Red | Una VPC por ambiente, sin NAT Gateway: las tasks van en subnets públicas y su security group solo acepta tráfico de los ALB ([ADR 0001](docs/adr/0001-sin-nat-gateway.md)) |
| Imágenes | ECR, un repositorio por servicio, tags inmutables iguales al SHA del commit |
| Secretos | Secrets Manager: la contraseña de la base la genera RDS y los secretos del admin se cargan aparte; ningún valor pasa por el código ni por el state |
| Serverless | Una Lambda health-checker (EventBridge cada 5 minutos) que publica la disponibilidad de los servicios, y una HTTP API con `GET /status` |
| Observabilidad | Logs JSON en CloudWatch, métricas, alarmas por email (SNS), dashboard y runbooks |
| Infraestructura como código | Terraform con módulos propios y un state por ambiente en S3 |

Los diagramas de la arquitectura, el pipeline, el branching y la observabilidad están en [docs/diagramas.md](docs/diagramas.md).

## Correr local

Requisitos: [Docker](https://docs.docker.com/get-docker/) 24+ y [Docker Compose](https://docs.docker.com/compose/install/) v2.20+.

Crear el archivo de variables a partir del ejemplo y completarlo (`DB_PASSWORD`, `ADMIN_USERNAME`, `ADMIN_PASSWORD`, `ADMIN_JWT_SECRET`). El compose no arranca si falta alguna:

```bash
cp .env.example .env
docker compose up --build
```

| Servicio | URL                   |
|----------|-----------------------|
| Tienda   | http://localhost:8080 |
| Admin    | http://localhost:8081 |

Las credenciales del admin son las de `ADMIN_USERNAME` y `ADMIN_PASSWORD` en tu `.env`. La base y Redis no publican puertos al host.

**Si ya tenías el proyecto levantado de antes:** Postgres guarda la contraseña solo cuando crea el volumen. Si cambiás `DB_PASSWORD`, borrá el volumen una vez (se pierden los datos locales): `docker compose down -v`.

```bash
docker compose down                     # detener
docker compose down -v                  # detener y borrar los volúmenes (resetea la base)
docker compose up --build <servicio>    # reconstruir un servicio
docker compose logs -f <servicio>       # ver los logs de un servicio
```

## Tests

Cada servicio con código propio tiene tests unitarios que corren en el CI (`.github/workflows/ci.yml`) y generan el reporte de coverage que usa Sonar. No necesitan base de datos: usan las implementaciones en memoria de cada servicio (SQLite en catalog y orders). ui y admin no tienen tests.

| Servicio | Cómo correrlos (desde la carpeta del servicio) | Reporte de coverage |
|--|--|--|
| cart | `python -m venv .venv`, `.venv/bin/python -m pip install -r requirements-dev.txt` y `.venv/bin/python -m pytest --cov=app --cov-report=xml` (en Windows, `.venv/Scripts/python`) | `coverage.xml` |
| catalog, orders | `go test ./... -coverpkg=./... -coverprofile=coverage.out` (sin Go instalado: `docker run --rm -v "$PWD:/src" -w /src golang:1.26.11 sh -c "go test ./..."`) | `coverage.out` |
| checkout | `node .yarn/releases/yarn-4.11.0.cjs test` | `coverage/lcov.info` |

`src/cart/requirements-dev.lock` fija con hashes todas las dependencias de test de cart. Hay que regenerarlo cuando cambian `requirements.txt` o `requirements-dev.txt`; si no, el CI prueba con versiones viejas. Desde `src/cart/` (con Python 3.12): `pip-compile --allow-unsafe --generate-hashes --output-file=requirements-dev.lock --pip-args='--only-binary=:all:' --strip-extras requirements-dev.txt`.

Lo mismo con `src/cart/requirements.lock`, que es lo que instala la imagen de cart: se regenera cuando cambia `requirements.txt`, con el mismo comando cambiando `requirements-dev` por `requirements`.

### Tests de integración (Postman)

`tests/postman/tero.postman_collection.json` recorre la tienda por el ALB público, como la UI: lista el catálogo, agrega un producto al carrito, carga el checkout, confirma la compra y verifica que la orden aparezca en orders. Cada corrida usa un cliente nuevo (`test-<timestamp>`). Hay un environment por ambiente en `tests/postman/environments/`; la URL se pasa al correrlo.

Corren después de cada deploy: en dev (`cd.yml`) y en test y prod (`promocion.yml`). El reporte JUnit queda como artefacto (`tests-integracion-<ambiente>`). Si fallan, el commit no se promueve: para ir a test tiene que haber pasado `deploy (dev)` y para ir a prod, `deploy (test)`.

A tener en cuenta:

- Para promover a prod, test tiene que estar levantado en cada release: la promoción exige que los tests hayan pasado ahí.
- Si dev estaba apagado al mergear, `deploy (dev)` queda en verde sin correr los tests, así que el gate hacia test no prueba nada. Los tests corren igual al desplegar en test, y eso es lo que exige prod.
- Los tests corren después del deploy: si fallan en prod, el job queda en rojo pero no vuelve a la versión anterior. Para volver atrás, ver [Rollback](#rollback).
- Cada corrida crea una orden real a nombre de "Juan Pérez" en la base del ambiente, también en prod.

También se puede importar la colección y el environment en Postman y correrla con Run collection (con `baseUrl` apuntando a la tienda). Desde la terminal, contra un ambiente levantado (con Docker y el `terraform init` de ese ambiente): `ENVIRONMENT=dev bash scripts/tests-integracion.sh`. Contra otra URL: `ENVIRONMENT=dev BASE_URL=http://localhost:8080 bash scripts/tests-integracion.sh`.

### Prueba de carga (k6)

`tests/k6/carga.js` simula 10 clientes durante 3 minutos contra el ALB público: miran el catálogo, agregan al carrito y uno de cada cinco compra. Tiene umbrales iguales a las alarmas (p95 menor a 1 segundo y menos de 1% de errores): si alguno no se cumple, k6 termina con error. No corre en el pipeline, porque necesita un ambiente levantado y genera carga real; se corre a mano. Los resultados de la última corrida están en [`docs/pruebas-de-carga.md`](docs/pruebas-de-carga.md).

```bash
BASE_URL=$(terraform -chdir=infra output -raw alb_url)
docker run --rm -i -e BASE_URL="$BASE_URL" grafana/k6:1.4.2 run - < tests/k6/carga.js
```

## Despliegue en AWS

La infraestructura está definida con Terraform en `infra/`. El orden, de cero a un ambiente funcionando:

1. Credenciales de la cuenta compartida (paso 0) y, una sola vez por cuenta, el bucket del state (paso 1) y los repositorios ECR (paso 3).
2. Imágenes en ECR: las sube el CD en cada merge a `develop` (ver [Pipelines](#pipelines-de-cicd)); a mano, con `./scripts/subir-imagenes.sh`.
3. Levantar el ambiente con Terraform (paso 4), por el pipeline de infraestructura (recomendado) o a mano.
4. Cargar los secretos del admin (paso 4), inicializar la base (paso 5) y verificar los servicios (paso 6).

Requisitos: [Terraform](https://developer.hashicorp.com/terraform/install) 1.10 o más nuevo (el pipeline usa 1.17.0), [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) v2, Docker y, para renovar las credenciales del pipeline, [gh](https://cli.github.com/) con sesión iniciada. Todos los comandos son bash: en Windows, correrlos en Git Bash (en PowerShell fallan cosas como `&&` y los `for`).

### 0. Credenciales de AWS

Toda la infraestructura vive en una única cuenta de AWS Academy, la de Nicolás. Quien quiera correr `terraform` desde su máquina necesita las credenciales de esa cuenta.

Desde el lab (AWS Details → AWS CLI) se copia el bloque de credenciales a `~/.aws/credentials`. Incluye `aws_session_token` y dura unas 4 horas. Para comprobar que funcionan:

```bash
aws sts get-caller-identity
```

Los pipelines usan las mismas credenciales como secrets del repo: ver [Renovar las credenciales de Academy](#renovar-las-credenciales-de-academy).

### 1. Bucket del state de Terraform (se crea una sola vez, a mano)

El state de Terraform se guarda en S3. Es lo único que no se crea con Terraform, porque tiene que existir antes de poder usarlo.

**El bucket `tero-tfstate` ya existe en la cuenta compartida. Si se usan sus credenciales, se puede saltear este paso.**

```bash
B=tero-tfstate
aws s3api create-bucket --bucket "$B" --region us-east-1
aws s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$B" --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-public-access-block --bucket "$B" --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```

El nombre de un bucket es único en todo AWS. Si `tero-tfstate` ya estuviera tomado, hay que elegir otro y cambiarlo en `infra/backend.tf` y en `infra/shared/backend.tf`. El locking es nativo de S3 (`use_lockfile`), sin tabla de DynamoDB.

### 2. Inicializar Terraform para un ambiente

Cada ambiente (`dev`, `test`, `prod`) tiene su propio state, dentro del mismo bucket. La key se pasa al inicializar:

```bash
cd infra
terraform init -backend-config=envs/backend-dev.hcl
terraform plan -var-file=envs/dev.tfvars -var image_tag=<sha> -var admin_ingress_cidr=<tu-ip>/32 -var alarm_email=<tu-email>
```

Sin `-var-file`, Terraform pregunta el valor de `environment` y `vpc_cidr`. `image_tag` es el tag de las imágenes en ECR (el SHA corto del commit) y es obligatorio, porque los tags son inmutables y no existe `latest`.

Para cambiar de ambiente: `terraform init -reconfigure -backend-config=envs/backend-<ambiente>.hcl` y usar `-var-file=envs/<ambiente>.tfvars`.

### 3. Repositorios ECR (stack compartido, se aplica una sola vez)

Los repositorios de imágenes son los mismos para dev, test y prod, así que viven en un stack aparte (`infra/shared/`) con su propio state (`shared/terraform.tfstate`). Se aplica una sola vez, no por ambiente:

```bash
cd infra/shared
terraform init
terraform apply
```

Crea un repositorio por servicio (`tero/ui`, `tero/catalog`, `tero/cart`, `tero/orders`, `tero/checkout`, `tero/admin`) con tags inmutables y escaneo al hacer push. La política de limpieza borra las imágenes sin tag después de 1 día y conserva las últimas 30 por repositorio. Las URLs quedan en el output `ecr_repository_urls`.

Los repositorios no se pueden destruir si tienen imágenes (`force_delete = false`), para no perder las que usa prod. Para borrarlos a propósito: `terraform destroy -var force_delete=true`.

Para subir las imágenes a mano (por ejemplo, la primera vez): `./scripts/subir-imagenes.sh [--tag <sha>]`. Construye las 6 para `linux/amd64` (la arquitectura de Fargate), sin atestaciones, y saltea las que ya existen.

### 4. Levantar un ambiente (red, base de datos, Redis y secretos)

**Por el pipeline (recomendado):** Actions → Infra → Run workflow → elegir el ambiente (prod pide aprobación). En un ambiente sin servicios, el pipeline despliega el SHA del commit desde el que se lanza y espera sus imágenes en ECR, así que hay que lanzarlo desde `develop` o desde la rama de release, nunca desde `main` (sus merge commits no tienen imagen).

**A mano**, desde `infra/`, con el ambiente elegido:

```bash
terraform init -reconfigure -backend-config=envs/backend-dev.hcl
terraform apply -var-file=envs/dev.tfvars -var image_tag=<sha> -var admin_ingress_cidr=<tu-ip>/32 -var alarm_email=<tu-email>
```

`admin_ingress_cidr` es el único origen que puede entrar al panel de admin (puerto 8081 del ALB). Tu IP: `curl -s https://checkip.amazonaws.com`. La UI es pública en el puerto 80. Las URLs salen en los outputs `alb_url` y `alb_admin_url`.

Crea la red, PostgreSQL en RDS y Redis en ElastiCache (los dos en las subnets privadas), los secretos del panel de admin, el cluster ECS y los seis servicios, los dos ALB, la Lambda health-checker con su API, las alarmas y el dashboard. RDS y ElastiCache tardan unos 15 minutos en crearse.

**La contraseña de la base no pasa por Terraform:** RDS la genera y la guarda en Secrets Manager (output `db_master_user_secret_arn`), y la rota cada 90 días (ver [Rotar una credencial](#rotar-una-credencial)).

**Los secretos de admin se crean vacíos.** Después de cada `apply` que los cree, hay que cargarles un valor aleatorio, sin que quede escrito en la terminal:

```bash
aws secretsmanager put-secret-value --secret-id tero/dev/admin-password --secret-string "$(openssl rand -base64 24)"
aws secretsmanager put-secret-value --secret-id tero/dev/admin-jwt-secret --secret-string "$(openssl rand -base64 24)"
```

Para otro ambiente, cambiar `dev` por `test` o `prod`. Después del primer apply, AWS manda un mail para confirmar la suscripción a las alarmas: hasta que no se confirma, no llega ningún aviso.

Los valores por defecto están pensados para Academy, donde todo se destruye y se recrea: la base no tiene protección contra borrado ni snapshot final, y los secretos se borran al instante. En prod se endurecen desde `envs/prod.tfvars`. Cada ambiente tiene sus valores en `infra/envs/<ambiente>.tfvars`:

| | dev | test | prod |
|--|--|--|--|
| Tasks por servicio | 1 | 1 | 2, repartidas entre las zonas |
| CPU / memoria por task | 256 / 512 MiB | 256 / 512 MiB | 512 / 1024 MiB |
| Retención de logs | 7 días | 14 días | 30 días |
| Protección contra borrado de la base | no | no | sí |
| Snapshot final al destruir | no | no | sí |
| Recuperación de secretos borrados | al instante | al instante | 7 días |
| Rotación de la contraseña de RDS | 90 días | 90 días | 90 días |

`image_tag`, `admin_ingress_cidr` y `alarm_email` no van en los `.tfvars`: el primero cambia en cada deploy, el segundo es la IP de quien despliega y el tercero es un email personal (el repo es público). Se pasan con `-var` o, en los pipelines, desde secrets.

**Destruir un ambiente** para no gastar presupuesto: `terraform destroy` con las mismas variables del `apply` (cualquier `image_tag` válido sirve). Avisar al equipo antes: la cuenta es compartida. Para destruir prod hay que sacar primero la protección de la base (`terraform apply -var-file=envs/prod.tfvars -var db_deletion_protection=false ...`) y después el `destroy`. Al destruir prod quedan dos cosas a tener en cuenta:

- **Snapshot final:** RDS guarda un snapshot `tero-prod-postgres-final-<fecha>`, uno por cada vez que se destruye. Ocupa espacio y gasta presupuesto, así que conviene borrar los que ya no sirvan:

  ```bash
  aws rds describe-db-snapshots --snapshot-type manual --query "DBSnapshots[].DBSnapshotIdentifier"
  aws rds delete-db-snapshot --db-snapshot-identifier tero-prod-postgres-final-<fecha>
  ```

- **Secretos de admin:** quedan reservados 7 días (`secrets_recovery_window_days`). Si se vuelve a levantar prod antes, el `apply` falla porque el nombre ya existe. Lo más simple es borrarlos del todo antes del `apply`: Terraform los crea de nuevo y se les carga un valor nuevo (paso de arriba).

  ```bash
  aws secretsmanager delete-secret --secret-id tero/prod/admin-password --force-delete-without-recovery
  aws secretsmanager delete-secret --secret-id tero/prod/admin-jwt-secret --force-delete-without-recovery
  ```

  Para conservar el valor anterior, en cambio, hay que recuperarlos (`aws secretsmanager restore-secret`) e importarlos al state de prod (`terraform import aws_secretsmanager_secret.admin_password <arn>`, lo mismo con `admin_jwt_secret`). Solo recuperarlos no alcanza: el `apply` falla igual porque el secreto existe y no está en el state.

### 5. Inicializar la base (una vez por ambiente)

RDS arranca vacío: solo existe `orders`. El script `init-db.sql` crea `catalogdb`, `cartdb`, los permisos y la tabla `cart_items`. Como RDS está en subnets privadas, se corre con una task one-off de ECS (imagen `postgres:16.13`) dentro de la VPC. Desde la raíz del repo, con las credenciales de la cuenta compartida y después del `apply`:

```bash
./scripts/init-db.sh
```

Imprime los logs y termina con código 0 si salió bien. Es idempotente: se puede repetir sin errores. Hay que hacerlo en cada ambiente nuevo (`dev`, `test`, `prod`), apuntando `terraform` al ambiente con `init -reconfigure` como en el paso 2. Si los servicios `catalog`, `carts` u `orders` fallan al arrancar por falta de tablas o bases, es lo que falta ejecutar.

### 6. Verificar los servicios

En un ambiente nuevo los servicios arrancan antes de que existan las bases y los valores de los secretos, así que los primeros intentos fallan. ECS los reintenta, pero si fallan muchas veces seguidas el circuit breaker corta el despliegue y el servicio queda en `FAILED`. Por eso el orden es `apply`, cargar los secretos (paso 4), `init-db.sh` (paso 5) y después revisar:

```bash
aws ecs describe-services --cluster tero-dev --services ui catalog carts orders checkout admin \
  --query "services[].[serviceName,runningCount,deployments[0].rolloutState]" --output text
```

Los seis tienen que estar en `COMPLETED` con una tarea corriendo. Si alguno quedó en `FAILED`, se relanza con:

```bash
aws ecs update-service --cluster tero-dev --service <servicio> --force-new-deployment
```

La tienda queda en el output `alb_url` y el panel de admin en `alb_admin_url` (usuario `admin`, la contraseña se lee con `aws secretsmanager get-secret-value --secret-id tero/dev/admin-password --query SecretString --output text`). Si el CD de un merge falló esperando que los servicios quedaran estables, se vuelve a correr su job `deploy (dev)`.

`carts` abre una sola conexión a la base al arrancar y no la recupera si se corta (reinicio o mantenimiento de RDS). Su `/health` no consulta la base, así que ECS lo sigue viendo sano, pero el carrito responde 500 con `connection already closed` en los logs. Se arregla con el mismo `--force-new-deployment` sobre `carts`.

## Pipelines de CI/CD

Todos los workflows están en `.github/workflows/`. Las actions de terceros están fijadas por hash de commit y las imágenes de herramientas por digest, así el resultado de un gate no cambia sin que cambie el repo.

| Workflow | Cuándo corre | Qué hace |
|--|--|--|
| `ci.yml` | PRs a `develop` y `main` y cualquier push | Build y tests solo de los servicios que cambiaron (matrix con filtro de rutas). El check `CI ok` resume la matrix |
| `sast.yml` | PRs y push a `develop` y `main` | Semgrep (`p/default`, `p/owasp-top-ten`, `p/secrets`): falla con hallazgos `ERROR` |
| `sca.yml` | PRs y push a `develop` y `main` | Trivy fs sobre las dependencias: falla con CRITICAL o HIGH que tengan parche |
| `secrets.yml` | PRs y push a `develop` y `main`, y a mano | Gitleaks: en PRs y push revisa los commits nuevos; a mano (`workflow_dispatch`) revisa todo el historial |
| `sonar.yml` | PRs a `develop` y `main` y push a `main` | Tests con coverage y análisis en SonarCloud, con quality gate que bloquea |
| `infra.yml` | PRs y push que tocan `infra/`, y a mano | `fmt`, `validate`, Checkov y `plan`; `apply` en dev al mergear y en cualquier ambiente a mano |
| `cd.yml` | Push a `develop` y tags `v*` | Build de las 6 imágenes, Trivy image, push a ECR y deploy en dev con tests de integración |
| `promocion.yml` | Push a `release/*` y a `main` | Promueve a test y a prod el mismo SHA, con gates y aprobación manual en prod |

**Dependabot** (`.github/dependabot.yml`) revisa cada lunes las dependencias de Go, npm, pip, las imágenes base de Docker y las actions, y abre PRs a `develop` que pasan por los mismos checks. Agrupa las minor y patch en un PR por ecosistema; las major llegan de a una.

**Branching (Git Flow simplificado):** `feature/DEV-<n>-...` sale de `develop` y vuelve por PR con squash, con los checks en verde y la aprobación de otra persona. `release/<x.y.z>` se corta desde `develop` y despliega en test. `main` recibe la release con merge commit (no squash) y despliega en prod. Los rulesets `protect-develop`, `protect-main` y `protect-release` hacen cumplir estas reglas, y el environment `prod` tiene required reviewers.

### Infraestructura (`infra.yml`)

| Evento | Qué hace |
|--|--|
| PR que toca `infra/` | `fmt -check`, `validate`, Checkov y `plan` de dev. El plan queda como comentario en el PR y como artefacto |
| Merge a `develop` que toca `infra/` | `plan` y `apply` en dev. Si dev está apagado, lo crea entero |
| A mano (Actions → Infra → Run workflow) | `plan` y `apply` en el ambiente elegido. En prod pide aprobación |

Como el repo es público, el plan nunca se imprime tal cual: `scripts/terraform-plan.sh` (lo usan `infra.yml`, `cd.yml` y `promocion.yml`) tapa toda IP `/32` antes de mostrarlo en el log, el comentario y el artefacto.

Checkov bloquea: un hallazgo nuevo hace fallar el PR. Se corrige, o se saltea con `#checkov:skip=<regla>:<motivo>` dentro del recurso, así la justificación queda junto al código. Para correrlo local: `docker run --rm -v "$PWD/infra:/infra" bridgecrew/checkov:3.4.6 -d /infra --framework terraform --compact` (la misma versión que usa el pipeline).

El pipeline no cambia la versión de la app: usa el `image_tag` que ya corre en el ambiente (o el SHA del commit, si todavía no hay servicios; en ese caso, antes del apply espera hasta 20 minutos a que el CD suba las imágenes de ese SHA a ECR y, si no aparecen, falla sin crear nada). Si las credenciales vencieron, el job `terraform` falla al configurar AWS: hay que renovarlas y volver a correrlo.

Los applies de un mismo ambiente comparten el grupo de concurrencia `terraform-apply-<ambiente>` con el CD y la promoción, así nunca corren dos `terraform apply` a la vez. GitHub conserva solo la última corrida en espera de cada grupo; como cada apply aplica el estado completo de su rama, la última representa todo lo anterior.

### Deploy a dev (`cd.yml`)

En cada merge a `develop`, después de subir las imágenes, el job `deploy (dev)` aplica Terraform con `image_tag` igual al SHA corto del commit, espera a que los servicios queden estables, verifica que todos corran ese `APP_VERSION` y corre los tests de integración.

- Si dev está apagado (no existe el cluster o el servicio), el deploy se omite con un aviso y las imágenes quedan en ECR. Se levanta dev con `infra.yml` y el próximo merge despliega.
- Si vencieron las credenciales, o falla cualquier otra consulta a AWS, el job falla: hay que renovarlas y volver a correrlo.
- Si dev se acaba de crear de cero, el deploy falla esperando a que los servicios queden estables hasta que se cargan los secretos de admin (paso 4) y se corre `init-db.sh` (paso 5). Después se vuelve a correr el job.
- Las imágenes se construyen una sola vez: si la de un SHA ya está en ECR, no se reconstruye. En un tag `v*`, la imagen de ese commit recibe además el semver.

### Promoción a test y prod (`promocion.yml`)

Un push a `release/*` promueve a test y un push a `main` promueve a prod. No reconstruye nada: despliega el SHA original del commit de `develop` (en un merge commit de `release/*` a `main` es el último commit de la rama de release), así dev, test y prod corren la misma imagen.

- Gates: antes de desplegar, el job `gates` verifica que en ese SHA hayan pasado `CI ok` (incluye los tests), `semgrep`, `trivy-fs` y `gitleaks`, que el deploy del ambiente anterior haya pasado con los tests de integración (`deploy (dev)` para test, `deploy (test)` para prod), que `sonarcloud` haya pasado en el PR que introdujo el commit (en el plan gratis de SonarCloud el quality gate solo existe en PRs y en `main`, no en los push a `develop`), y que las 6 imágenes estén en ECR. Si algo falla, no se promueve.
- prod usa `environment: prod`, con aprobación manual (required reviewers).
- El ambiente tiene que estar levantado (con Infra): si no, el job falla en vez de omitirse.
- `release/*` se mergea a `main` con merge commit, sin squash: con squash se pierde el SHA original y no hay imagen para ese commit.
- Un commit directo en `release/*` no tiene imagen ni los checks de `semgrep`, `trivy-fs` y `gitleaks`, así que el gate lo frena. Los fixes de una release se hacen por `develop` y se corta una release nueva.

**Hacer una release**, paso a paso (en Git Bash):

1. Mergear a `develop` todo lo que va en la release y esperar el CD en verde (las imágenes del último SHA en ECR).
2. Levantar test con Infra (Run workflow, `environment=test`, desde `develop`), cargar los secretos de admin, `init-db.sh` y force-new-deployment (pasos 4 a 6).
3. Cortar la release desde `develop`. El push dispara la promoción a test:

   ```bash
   git checkout develop && git pull
   git checkout -b release/<x.y.z>
   git push -u origin release/<x.y.z>
   ```

4. Levantar prod igual que test (`environment=prod`, con aprobación). Si prod se destruyó hace menos de 7 días, borrar antes sus secretos de admin (ver el paso 4).
5. Abrir el PR `release/<x.y.z>` → `main`, aprobarlo y mergearlo con merge commit. Se dispara la promoción a prod: gates, aprobación del environment, deploy, verificación y tests de integración.
6. Crear el tag sobre `main`: `git tag -a v<x.y.z> <merge commit> -m "Release <x.y.z>"` y `git push origin v<x.y.z>`.
7. Destruir test y prod.

### Calidad (`sonar.yml`)

`.github/workflows/sonar.yml` analiza el código en SonarCloud (proyecto `nicolasamoroso_Tero`) en cada PR a `develop` y `main` y en cada push a `main`. No corre en los push a `develop` porque en el plan gratis de SonarCloud solo la rama principal tiene quality gate; el gate de `develop` se aplica en el PR, antes de mergear. Necesita el secret `SONAR_TOKEN` (también cargado para Dependabot), y en SonarCloud el Automatic Analysis tiene que estar desactivado y el New Code de `main` en "Previous version".

La base es la del laboratorio de SonarCloud (T02): `sonarqube-scan-action` y un `sonar-project.properties` en la raíz. Se agregan dos cosas que el laboratorio no tiene:

- **Coverage.** Antes del análisis corre los tests de catalog, orders, cart y checkout y le pasa los reportes a Sonar. Corre siempre los cuatro, no solo los que cambiaron, para que el coverage de los servicios sin cambios no aparezca en 0.
- **Quality gate que bloquea.** Con `sonar.qualitygate.wait=true` el job espera el resultado del quality gate y falla si no pasa. En el laboratorio el gate solo se ve en SonarCloud y el pipeline sigue igual.

Como el workflow instala dependencias para correr los tests, Sonar también lo analiza: `pip` instala solo paquetes binarios desde un lock con hashes (`--only-binary :all: --require-hashes`) y `yarn` no corre los scripts de instalación (`YARN_ENABLE_SCRIPTS=false`).

## Observabilidad

### Logs

Los 6 servicios escriben una línea JSON por evento, con el mismo esquema: `timestamp`, `level`, `service`, `message` y, en cada request, `method`, `path`, `status`, `duration_ms` y `remote_ip`. `/health` y `/metrics` no se loguean. El driver `awslogs` los lleva a CloudWatch Logs (`/ecs/tero-<ambiente>/<servicio>`).

La consulta guardada de Logs Insights `tero-<ambiente>/errores-por-servicio` cuenta los errores por servicio en los 6 log groups (CloudWatch → Logs Insights → Queries).

### Alarmas

Terraform crea alarmas de CloudWatch que avisan por email a través de un tópico SNS (`tero-<ambiente>-alarmas`), cuando se disparan y cuando vuelven a OK:

| Alarma | Condición | Runbook |
|--|--|--|
| 5XX (ALB público e interno) | Más de 5 respuestas 5XX en 5 minutos | [disponibilidad](docs/runbooks/disponibilidad.md) |
| Unhealthy (un servicio) | Al menos una task no pasa el health check durante 2 minutos | [disponibilidad](docs/runbooks/disponibilidad.md) |
| p95 (ALB público e interno) | El p95 del tiempo de respuesta supera 1 segundo en 5 minutos | [rendimiento](docs/runbooks/rendimiento.md) |
| CPU (un servicio) | Más de 80% de CPU durante 10 minutos | [recursos](docs/runbooks/recursos.md) |
| Availability (health-checker) | Algún servicio del ALB interno no responde su `/health` en dos chequeos seguidos, o la Lambda deja de correr | [disponibilidad](docs/runbooks/disponibilidad.md) |

El tópico está cifrado con una clave de KMS propia (`alias/tero-<ambiente>-alarmas`, con rotación anual), porque la clave administrada `aws/sns` no deja publicar a CloudWatch. El email sale de `alarm_email` (secret `ALARM_EMAIL` en los pipelines). Cada runbook explica cómo confirmar, las causas probables con sus comandos, cómo mitigar y cómo cerrar.

### Health-checker

Una Lambda (`tero-<ambiente>-health-checker`, código en `infra/modules/health-checker/lambda/`) corre cada 5 minutos por una regla de EventBridge. Llama al `/health` de catalog, carts, orders y checkout a través del ALB interno y publica la métrica `Tero/Availability`: `Healthy` por servicio (1 o 0) y `Availability`, el porcentaje de servicios sanos, que es la que mira su alarma.

- Corre dentro de la VPC, en las subnets privadas, porque el ALB interno solo se alcanza desde ahí. Tiene su propio security group, que solo sale hacia los puertos del ALB interno.
- Esas subnets no tienen salida a Internet (no hay NAT, ADR 0001), así que la métrica no se publica con la API de CloudWatch: se escribe en el log con el formato EMF (Embedded Metric Format) y CloudWatch la convierte en métrica. Así no hace falta un VPC endpoint, que tiene costo por hora.
- ui y admin no entran: están solo en el ALB público, que desde las subnets privadas no se alcanza. Los cubren las alarmas de unhealthy.
- La lista de servicios no va en variables de entorno: Terraform la mete en el zip como `targets.json`, junto al código. Así la Lambda no guarda configuración que haya que cifrar con una clave propia.

**Estado desde afuera (`GET /status`).** Una HTTP API de API Gateway expone la misma Lambda en el output `health_status_url`. Responde 200 si los 4 servicios están sanos y 503 si alguno no, con el detalle en JSON. No publica métricas, así las consultas no cambian lo que mira la alarma. Tiene throttling en el stage (1 request por segundo en promedio, 2 de golpe): pasado eso responde 429.

```bash
curl -s "$(terraform -chdir=infra output -raw health_status_url)"
aws lambda invoke --function-name tero-dev-health-checker salida.json && cat salida.json   # como EventBridge, publicando métricas
```

### Dashboard

Terraform crea un dashboard de CloudWatch por ambiente (`tero-<ambiente>`, URL en el output `dashboard_url`). Es lo primero que se abre cuando salta una alarma (alarma → dashboard → logs), y tiene los mismos umbrales dibujados como línea horizontal:

| Fila | Qué muestra | De dónde sale |
|--|--|--|
| Disponibilidad | % de servicios sanos y health check por servicio | Métrica `Tero/Availability` de la Lambda health-checker |
| Servicios | CPU y memoria (%), red y tasks corriendo por servicio | `AWS/ECS` y Container Insights (`ECS/ContainerInsights`) |
| ALBs | Requests, tiempo de respuesta p95 y respuestas 5XX, del ALB público y del interno | `AWS/ApplicationELB` |
| Base de datos | CPU y conexiones abiertas de RDS | `AWS/RDS` |
| Logs | Errores por servicio (la misma consulta guardada `tero-<ambiente>/errores-por-servicio`) y los últimos 20 errores con hora, servicio, mensaje, path y status. Los errores que no vienen de un request, como los de arranque, salen con path y status vacíos | Logs Insights sobre los log groups de los 6 servicios |

## Operación: rollback, credenciales y secretos

### Rollback

El porqué de este esquema está en el [ADR 0009](docs/adr/0009-tag-de-imagen-igual-al-sha-y-rollback.md).

- **Automático:** si las tasks de una versión nueva no arrancan, el circuit breaker de ECS vuelve solo a la versión anterior, y el job del CD o de la promoción falla en la verificación de `APP_VERSION`.
- **A una versión que sí arrancó pero anda mal:** la salida definitiva es revertir el commit en `develop` (`git revert`); el CD despliega el revert en dev, y después se promueve como cualquier release. Si urge, se aplica a mano la versión anterior, cuya imagen sigue en ECR (se conservan las últimas 30 por repositorio):

  ```bash
  cd infra
  terraform init -reconfigure -backend-config=envs/backend-<ambiente>.hcl
  terraform apply -var-file=envs/<ambiente>.tfvars -var image_tag=<sha anterior> \
    -var admin_ingress_cidr=<tu-ip>/32 -var alarm_email=<email>
  ```

  Es temporal: el próximo deploy vuelve a poner la versión de la rama. Para saber qué versión corre: `APP_VERSION` en la task definition de cada servicio (`aws ecs describe-task-definition`) o el log del job de verificación.

### Renovar las credenciales de Academy

Las credenciales del lab duran unas 4 horas y se anulan cuando termina la sesión o alguien hace *End Lab* / *Start Lab* (error `voc-cancel-cred`). Al empezar cada sesión:

1. Copiar las credenciales nuevas del lab (AWS Details → AWS CLI) a `~/.aws/credentials`.
2. Actualizar los secrets del repo que usan los pipelines (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`), porque Academy no permite OIDC:

   ```bash
   ./scripts/renovar-credenciales-aws.sh            # --dry-run valida sin subir nada
   ```

   Requiere `aws` y `gh` con sesión iniciada, y solo sube credenciales válidas de la cuenta compartida (comprueba que accedan al bucket del state). Al final renueva el entorno de las Lambdas health-checker desplegadas: con la sesión nueva dejan de valer las credenciales viejas del `LabRole`, y una Lambda que reusa el entorno anterior sigue corriendo pero no puede escribir su log, así que deja de llegar la métrica de disponibilidad.

Solo el dueño del repo puede actualizar los secrets. Avisar al equipo antes de reiniciar el lab: corta las credenciales de todos.

### Rotar una credencial

| Credencial | Cómo se rota |
|--|--|
| Contraseña de RDS | RDS la rota sola cada 90 días. A mano: `aws secretsmanager rotate-secret --secret-id <ARN del output db_master_user_secret_arn>`. En los dos casos, después hay que redesplegar catalog, carts, orders y admin, porque ECS les pasa la contraseña solo al arrancar (ver el [runbook de disponibilidad](docs/runbooks/disponibilidad.md)) |
| Secretos del admin | `put-secret-value` con un valor nuevo (paso 4) y `--force-new-deployment` de admin |
| Credenciales de AWS del pipeline | `./scripts/renovar-credenciales-aws.sh` con las credenciales nuevas del lab |
| `SONAR_TOKEN` | Generar un token nuevo en SonarCloud (My Account → Security), actualizar el secret del repo y el de Dependabot, y revocar el viejo |
| `ADMIN_INGRESS_CIDR` | Actualizar el secret con la IP nueva (`<ip>/32`); el próximo apply cambia la regla del ALB |

Para redesplegar después de rotar la contraseña de RDS:

```bash
for s in catalog carts orders admin; do
  aws ecs update-service --cluster tero-<ambiente> --service $s --force-new-deployment --query 'service.serviceName' --output text
done
```

## Variables y secrets

### Secrets de GitHub

| Secret | Para qué | Quién lo usa |
|--|--|--|
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | Credenciales del lab de Academy | `infra.yml`, `cd.yml`, `promocion.yml` |
| `ADMIN_INGRESS_CIDR` | IP desde la que se entra al panel de admin (`<ip>/32`) | Terraform (`admin_ingress_cidr`) |
| `ALARM_EMAIL` | Email que recibe las alarmas | Terraform (`alarm_email`) |
| `SONAR_TOKEN` | Token de SonarCloud (también como secret de Dependabot) | `sonar.yml` |

Environments de GitHub: `dev`, `test` y `prod`; `prod` con required reviewers.

### Variables de Terraform

| Variable | Dónde se define | Descripción |
|--|--|--|
| `environment`, `vpc_cidr` | `envs/<ambiente>.tfvars` | Ambiente y CIDR de su VPC |
| `service_cpu`, `service_memory`, `service_desired_count` | `envs/<ambiente>.tfvars` | Tamaño y cantidad de tasks por servicio |
| `db_instance_class`, `cache_node_type` | `envs/<ambiente>.tfvars` | Tamaño de RDS y de Redis |
| `db_deletion_protection`, `db_skip_final_snapshot`, `secrets_recovery_window_days` | `envs/<ambiente>.tfvars` | Protecciones de prod |
| `db_password_rotation_days` | `envs/<ambiente>.tfvars` | Cada cuántos días rota RDS la contraseña (máximo 90) |
| `log_retention_days` | `envs/<ambiente>.tfvars` | Retención de los logs |
| `image_tag` | `-var` (el CD usa el SHA del commit) | Tag de las imágenes en ECR. Obligatoria |
| `admin_ingress_cidr` | `-var` o secret `ADMIN_INGRESS_CIDR` | Origen permitido en el puerto 8081 |
| `alarm_email` | `-var` o secret `ALARM_EMAIL` | Email de las alarmas (sensible) |
| `region`, `project`, `admin_username` | defaults en `variables.tf` | `us-east-1`, `tero` y `admin` |

### Variables de entorno de la aplicación

En AWS las define Terraform en cada task definition (las URLs apuntan al ALB interno y los secretos salen de Secrets Manager). Local las define `docker-compose.yml` y el `.env`.

**UI**

| Variable                        | Descripción                  | Default               |
|---------------------------------|------------------------------|-----------------------|
| `RETAIL_UI_ENDPOINTS_CATALOG`   | URL del servicio catalog     | `http://catalog:8080` |
| `RETAIL_UI_ENDPOINTS_CARTS`     | URL del servicio cart        | `http://carts:8080`   |
| `RETAIL_UI_ENDPOINTS_CHECKOUT`  | URL del servicio checkout    | `http://checkout:8080`|
| `RETAIL_UI_ENDPOINTS_ORDERS`    | URL del servicio orders      | `http://orders:8080`  |

**Catalog / Orders / Cart**

| Variable                               | Descripción           | Default                       |
|----------------------------------------|-----------------------|-------------------------------|
| `RETAIL_CATALOG_PERSISTENCE_PROVIDER`  | Tipo de persistencia  | `postgres`                    |
| `RETAIL_CATALOG_PERSISTENCE_ENDPOINT`  | Host:Puerto de la DB  | `db:5432`                     |
| `DB_PASSWORD`                          | Contraseña PostgreSQL | — (obligatoria, va en `.env`) |

**Checkout**

| Variable                                   | Descripción              | Default               |
|--------------------------------------------|--------------------------|------------------------|
| `RETAIL_CHECKOUT_PERSISTENCE_PROVIDER`     | Tipo de persistencia     | `redis`               |
| `RETAIL_CHECKOUT_PERSISTENCE_REDIS_URL`    | URL de Redis             | `redis://redis:6379`  |
| `RETAIL_CHECKOUT_ENDPOINTS_ORDERS`         | URL del servicio orders  | `http://orders:8080`  |

**Admin**

| Variable            | Descripción                | Default                       |
|---------------------|----------------------------|-------------------------------|
| `ADMIN_USERNAME`    | Usuario administrador      | — (obligatoria, va en `.env`) |
| `ADMIN_PASSWORD`    | Contraseña administrador   | — (obligatoria, va en `.env`) |
| `ADMIN_JWT_SECRET`  | Secreto para tokens JWT    | — (obligatoria, va en `.env`) |

## Limitaciones de AWS Academy

- Las credenciales duran unas 4 horas y se anulan al terminar la sesión: ver [Renovar las credenciales de Academy](#renovar-las-credenciales-de-academy).
- No se puede usar OIDC desde GitHub Actions: los pipelines usan las credenciales del lab como secrets del repo.
- No se pueden crear roles de IAM: el código usa el `LabRole` que ya existe (para ECS y para la Lambda).
- No se pueden crear namespaces de Cloud Map, así que no sirven Service Connect ni el service discovery de ECS. Los servicios se llaman entre sí por un ALB interno, que es un segundo ALB por ambiente y suma costo por hora mientras el ambiente está levantado. Por eso conviene hacer `terraform destroy` al terminar el día.
- No hay dominio propio, así que no hay certificado de ACM: los ALB escuchan solo HTTP (ADR 0003).
- El presupuesto es compartido: sin NAT Gateway (ADR 0001), tamaños mínimos y ambientes que se destruyen cuando no se usan.
- Si el lab se recrea con otra cuenta de AWS, el bucket del state no existe y hay que repetir el paso 1.
- **Lo notamos en dev (DEV-56):** con la sesión nueva también dejan de valer las credenciales viejas del `LabRole` que usa la Lambda health-checker. La Lambda reusaba el entorno de la sesión anterior: seguía corriendo cada 5 minutos, pero no podía escribir su log, y como la métrica `Tero/Availability` sale del log (EMF), dejó de llegar. El dashboard quedó vacío y la alarma `availability` pasó a ALARM por falta de datos; los servicios de ECS no tuvieron el problema porque se redesplegaron con credenciales nuevas. Se corrigió en `renovar-credenciales-aws.sh`: después de subir los secrets, fuerza un entorno nuevo en cada Lambda `*-health-checker` desplegada (sube el timeout 1 segundo y lo vuelve al valor original, así Terraform no ve diferencias). Si no se corrió el script, el arreglo a mano está en el [runbook de disponibilidad](docs/runbooks/disponibilidad.md).

## La aplicación

```
          ┌──────────────────────────────────────────────────┐
          │               Usuario / Navegador                │
          └────────────────────────┬─────────────────────────┘
                                   │ HTTP
          ┌────────────────────────▼─────────────────────────┐
          │                   UI  :8080                      │
          │            Node.js 22 / Express                  │
          └───────┬──────────┬──────────┬────────────┬───────┘
                  │          │          │            │  HTTP (proxy)
        ┌─────────▼────┐ ┌───▼─────┐ ┌──▼────────┐ ┌▼──────────┐
        │   Catalog    │ │  Cart   │ │ Checkout  │ │  Orders   │
        │    :8080     │ │  :8080  │ │  :8080    │ │  :8080    │
        │  Go / Gin    │ │ Python  │ │ NestJS/TS │ │ Go / Gin  │
        └──────┬───────┘ └────┬────┘ └─────┬─────┘ └─────┬─────┘
               │              │            │  HTTP        │
               │              │            └─────────────►│
               │              │     ┌───────────────┐     │
               │              │     │    Redis 7    │◄────┤
               │              │     └───────────────┘     │
               └──────────────┴───────────────────────────┘
                                          │
        ┌─────────────────────────────────▼──────────────────────┐
        │                      PostgreSQL 16                     │
        │          catalogdb     │    cartdb    │    orders      │
        └────────────────────────────────────────────────────────┘

          ┌──────────────────────────────────────────────────┐
          │                  Admin  :8081                    │
          │            Node.js 22 / Express                  │
          └────────────────────────┬─────────────────────────┘
                                   │ SQL directo
          ┌────────────────────────▼─────────────────────────┐
          │                  PostgreSQL 16                   │
          └──────────────────────────────────────────────────┘
```

### Flujo de comunicación

| Origen     | Destino    | Protocolo | Descripción                              |
|------------|------------|-----------|------------------------------------------|
| UI         | Catalog    | HTTP REST | Listar y consultar productos             |
| UI         | Cart       | HTTP REST | Agregar, quitar y consultar carrito      |
| UI         | Checkout   | HTTP REST | Iniciar y confirmar el proceso de pago   |
| UI         | Orders     | HTTP REST | Consultar historial de órdenes           |
| Checkout   | Orders     | HTTP REST | Crear orden al confirmar checkout        |
| Checkout   | Redis      | TCP       | Persistencia de sesión de checkout       |
| Catalog    | PostgreSQL | TCP       | Base de datos `catalogdb`                |
| Cart       | PostgreSQL | TCP       | Base de datos `cartdb`                   |
| Orders     | PostgreSQL | TCP       | Base de datos `orders`                   |
| Admin      | PostgreSQL | TCP       | Acceso directo a todas las bases         |

En AWS, las llamadas HTTP entre servicios pasan por el ALB interno y la base y Redis son RDS y ElastiCache.

### Tecnologías por servicio

| Servicio     | Lenguaje       | Framework        | Imagen final                                      | Persistencia      | Puerto externo |
|--------------|----------------|------------------|---------------------------------------------------|-------------------|----------------|
| **ui**       | TypeScript     | Express          | `node:22.23.5-alpine`, usuario `node`             | —                 | 8080           |
| **catalog**  | Go 1.26        | Gin + GORM       | `distroless/static-debian12:nonroot`              | PostgreSQL        | —              |
| **cart**     | Python 3.12    | FastAPI          | `python:3.12.16-slim`, usuario sin privilegios    | PostgreSQL        | —              |
| **checkout** | TypeScript     | NestJS           | `node:22.23.5-alpine`, usuario `node`             | Redis             | —              |
| **orders**   | Go 1.26        | Gin + GORM       | `distroless/static-debian12:nonroot`              | PostgreSQL        | —              |
| **admin**    | TypeScript     | Express          | `node:22.23.5-alpine`, usuario `node`             | PostgreSQL        | 8081           |

Los Dockerfiles son multi-stage, corren sin root y tienen `.dockerignore`. Las versiones exactas de las imágenes base están fijadas en cada `Dockerfile`.

### Dependencias clave

| Servicio     | Dependencias destacadas                                               |
|--------------|-----------------------------------------------------------------------|
| **catalog**  | `gin-gonic/gin`, `gorm`, `go-gorm/postgres`, OpenTelemetry           |
| **cart**     | `FastAPI`, `Uvicorn`, `Pydantic`, `psycopg2`, Prometheus client       |
| **checkout** | `NestJS`, `ioredis`, `class-validator`, OpenTelemetry                 |
| **orders**   | `gin-gonic/gin`, `gorm`, `go-gorm/postgres`, Prometheus              |
| **ui**       | `express`, `http-proxy-middleware`                                    |
| **admin**    | `express`, `pg`, `jsonwebtoken`, `cookie-parser`                      |

## Estructura del repositorio

```
.
├── docker-compose.yml          # entorno local
├── init-db.sql                 # bases, permisos y tablas (local y en RDS)
├── sonar-project.properties
├── src/                        # los 6 servicios, cada uno con su Dockerfile
│   ├── ui/  admin/  checkout/  # TypeScript
│   ├── catalog/  orders/       # Go
│   └── cart/                   # Python
├── infra/                      # Terraform de cada ambiente
│   ├── envs/                   # <ambiente>.tfvars y backend-<ambiente>.hcl
│   ├── modules/                # network, ecs-cluster, ecs-service, alb, internal-alb,
│   │                           # database, cache, ecr, alarms, dashboard, health-checker
│   └── shared/                 # stack compartido: repositorios ECR
├── .github/
│   ├── workflows/              # ci, sast, sca, secrets, sonar, infra, cd, promocion
│   └── dependabot.yml          # actualizaciones de dependencias
├── scripts/                    # init-db, renovar-credenciales-aws, subir-imagenes,
│                               # terraform-plan, tests-integracion
├── tests/
│   ├── postman/                # tests de integración
│   └── k6/                     # prueba de carga
└── docs/
    ├── adr/                    # decisiones de diseño (índice en adr/README.md)
    ├── runbooks/               # qué hacer cuando salta cada alarma
    ├── diagramas.md
    └── pruebas-de-carga.md
```

## Uso de IA generativa

**Herramientas:** Claude Code (Anthropic), en la terminal y conectado a GitHub y Linear.

**En qué se usó:**

- **Revisión de PRs:** doble revisión con IA de los cambios contra la consigna y el código desplegado, y proponer comentarios. La aprobación y el merge los hizo siempre una persona del equipo.
- **Código e infraestructura:** borradores de módulos de Terraform, workflows de GitHub Actions y scripts de bash, que después revisamos, probamos en dev y pasaron por los mismos checks que el resto (CI, Semgrep, Trivy, Gitleaks, Checkov y Sonar).
- **Diagnóstico de fallas:** leer los logs de los pipelines y de CloudWatch para encontrar la causa (por ejemplo el quality gate de Sonar en main, DEV-54, y la Lambda sin métricas, DEV-56).

**Límites que pusimos:**

- No le dimos contraseñas ni tokens. Las credenciales de AWS, SonarCloud y GitHub las cargamos a mano.
- Toda acción sobre la infraestructura compartida (destruir ambientes, cancelar o lanzar pipelines, borrar secretos) necesitó nuestra confirmación explícita.

**Qué aprendimos:** la IA acelera mucho lo repetitivo y la lectura de logs, pero se equivoca con confianza: el README llegó a decir que alcanzaba con restaurar un secreto borrado, y no alcanzaba. Por eso todo lo que entró al repo pasó por review y por los mismos controles del pipeline.
