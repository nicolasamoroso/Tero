# Diagramas de Tero

Los diagramas están escritos en [Mermaid](https://mermaid.js.org/), así que GitHub los muestra renderizados y se versionan junto con el código.

1. [Arquitectura general en AWS](#1-arquitectura-general-en-aws)
2. [Pipeline CI/CD con las etapas de seguridad](#2-pipeline-cicd-con-las-etapas-de-seguridad)
3. [Modelo de branching](#3-modelo-de-branching)
4. [Flujo de observabilidad](#4-flujo-de-observabilidad)

## 1. Arquitectura general en AWS

El usuario entra por el ALB público (UI en el puerto 80 y panel de admin en el 8081, este último solo desde la IP permitida). La UI llama al resto de los servicios a través de un ALB interno, con un puerto por servicio. Las bases de datos y la Lambda health-checker están en subnets privadas: la Lambda chequea cada servicio del ALB interno y se consulta desde afuera por una API Gateway (`GET /status`). Las tasks de Fargate van en subnets públicas sin NAT Gateway para cuidar el presupuesto (ver [ADR 0001](adr/0001-sin-nat-gateway.md)).

```mermaid
flowchart TB
    usuario([Usuario])
    adminu([Administrador<br/>IP permitida])

    subgraph aws["AWS · us-east-1"]
        ecr[("ECR<br/>imágenes<br/>stack compartido")]
        sm["Secrets Manager<br/>admin y base de datos"]
        cw["CloudWatch<br/>logs, métricas y alarmas"]

        subgraph vpc["VPC por ambiente (dev, test y prod)"]
            alb["ALB público<br/>:80 a ui, :8081 a admin"]
            ialb["ALB interno<br/>catalog :8082, carts :8083<br/>orders :8084, checkout :8085"]

            subgraph pub["Subnets públicas: ECS Fargate, sin NAT"]
                subgraph front["Expuestos"]
                    ui["ui<br/>Node.js"]
                    admin["admin<br/>Node.js"]
                end
                subgraph back["Internos"]
                    catalog["catalog<br/>Go"]
                    carts["carts<br/>Python"]
                    orders["orders<br/>Go"]
                    checkout["checkout<br/>NestJS"]
                end
            end

            subgraph priv["Subnets privadas"]
                rds[("RDS PostgreSQL<br/>catalogdb, cartdb y orders")]
                redis[("ElastiCache Redis")]
                lam["Lambda health-checker<br/>cada 5 minutos"]
            end
        end

        apigw["API Gateway<br/>GET /status"]
    end

    usuario -->|"HTTP :80"| alb
    adminu -->|"HTTP :8081"| alb
    alb --> front
    ui -->|"proxy /api/*"| ialb
    ialb --> back
    checkout -->|"crear orden"| ialb
    catalog & carts & orders & admin -->|"SQL"| rds
    checkout -->|"TCP"| redis
    lam -->|"GET /health"| ialb
    apigw --> lam
    lam -.->|"log con EMF"| cw
    ecr -.->|"imágenes"| pub
    sm -.->|"secretos"| pub
    pub -.->|"logs JSON"| cw
```

## 2. Pipeline CI/CD con las etapas de seguridad

En cada pull request corren en paralelo los tests y los controles de seguridad y calidad. Con la aprobación de otra persona se hace squash merge a `develop`, y el CD construye las imágenes, las escanea con Trivy, las sube a ECR y las despliega en dev. La promoción a test y a prod no reconstruye nada: despliega el mismo SHA que ya pasó por `develop`, y prod pide aprobación manual. En test y en prod el deploy termina con los tests de integración.

```mermaid
flowchart TB
    dev([Desarrollador]) -->|"PR hacia develop"| pr

    subgraph pr["Pull request: corre en paralelo"]
        direction LR
        ci["CI<br/>cambios, build y tests<br/>por servicio"]
        sast["SAST<br/>Semgrep"]
        sca["SCA<br/>Trivy fs"]
        sec["Secretos<br/>Gitleaks"]
        sonar["Calidad<br/>SonarCloud<br/>quality gate"]
        infra["Infra, si toca infra/<br/>fmt, validate,<br/>Checkov y plan"]
    end

    pr --> rev{"Aprobación de<br/>otra persona"}
    rev -->|"squash merge a develop"| cd

    subgraph cd["Push a develop: CD"]
        direction LR
        img["Build de<br/>cada imagen"] --> trivyi["Trivy de<br/>la imagen"]
        trivyi --> ecr[("Push a ECR<br/>tag: SHA corto")]
        ecr --> depdev["Deploy en dev<br/>terraform apply"]
        depdev --> tint["Verificar versión y<br/>tests de integración<br/>Postman"]
    end

    cd -->|"push a release/*"| prom

    subgraph prom["Promoción: mismo SHA, sin reconstruir"]
        direction LR
        gt["Gates sobre el SHA<br/>CI, Semgrep, Trivy fs, Gitleaks,<br/>Sonar del PR, deploy anterior<br/>e imágenes en ECR"] --> dtest["Deploy en test<br/>y tests de integración"]
        dtest -->|"merge commit a main"| gt2["Gates y<br/>deploy de test OK"]
        gt2 --> appr{{"Aprobación manual<br/>environment prod"}}
        appr --> dprod["Deploy en prod<br/>y tests de integración"]
    end
```

## 3. Modelo de branching

Git Flow simplificado: las features salen de `develop` y vuelven por pull request con squash merge. Para promover se corta una rama `release/*` desde `develop` (despliega en test) y se mergea a `main` con merge commit, no con squash, para conservar el SHA de la imagen que ya se construyó y probó (despliega en prod, con aprobación manual). Los arreglos de una release no se commitean en la rama de release: se hacen por `develop` y se corta una release nueva.

```mermaid
flowchart LR
    feat["feature/*<br/>una rama por card"] -->|"PR, aprobación y checks en verde<br/>squash merge"| develop
    develop["develop<br/>integración<br/>el CD despliega en dev"] -->|"se corta la release"| rel
    rel["release/*<br/>despliega en test<br/>pasando los gates"] -->|"merge commit<br/>sin squash"| main
    main["main<br/>despliega en prod<br/>con aprobación manual"] -->|"tag v*"| tag(["v0.2.0<br/>imagen con semver"])
    rel -.->|"los fixes se hacen en develop<br/>y se corta una release nueva"| develop
```

## 4. Flujo de observabilidad

Los servicios escriben logs JSON por stdout y el driver `awslogs` los lleva a CloudWatch Logs, donde se consultan con Logs Insights. Las métricas del ALB y de ECS, más la disponibilidad, alimentan las alarmas. La disponibilidad la calcula una Lambda de health check que consulta los 4 servicios del ALB interno (`ui` y `admin` no se alcanzan sin NAT: los cubren las alarmas de unhealthy) y la publica escribiendo en su log en formato EMF, de donde CloudWatch extrae la métrica `Tero/Availability`. Cada alarma avisa por SNS al mail del equipo, y el [runbook](runbooks/) correspondiente indica cómo seguir: alarma, dashboard y logs.

```mermaid
flowchart TB
    chaos["Chaos de catalog<br/>/chaos, pruebas de alarmas"] -.-> svc

    subgraph app["ECS Fargate"]
        svc["ui, admin, catalog, carts, orders y checkout<br/>logs JSON por stdout"]
    end

    subgraph hc["Chequeo de disponibilidad"]
        direction LR
        evb["EventBridge<br/>programado"] --> lam["Lambda health-checker<br/>GET /health de los 4 servicios internos"]
        apigw["API Gateway<br/>GET /status"] --> lam
    end

    alb["ALB público e interno<br/>5xx, latencia p95, hosts sanos"]
    ialb["ALB interno<br/>catalog, carts, orders y checkout"]
    logs[("CloudWatch Logs<br/>/ecs/tero-ambiente/servicio")]
    met[("CloudWatch Metrics<br/>AWS/ApplicationELB, AWS/ECS<br/>y Tero/Availability")]
    ins["Logs Insights<br/>consulta errores-por-servicio"]
    alarmas{{"Alarmas<br/>5xx, p95, unhealthy, cpu y availability"}}
    sns["SNS<br/>tero-ambiente-alarmas"]
    mail([Mail del equipo])
    rb["Runbooks<br/>disponibilidad, rendimiento y recursos"]
    dash["Dashboard tero-ambiente<br/>métricas y logs"]

    svc -->|"driver awslogs"| logs
    svc -->|"CPU y memoria"| met
    alb -->|"métricas"| met
    lam -->|"GET /health"| ialb
    ialb --> svc
    lam -->|"log con EMF"| logs
    logs -->|"EMF: Tero/Availability"| met
    logs --> ins
    logs --> dash
    met --> dash
    met --> alarmas
    alarmas --> sns --> mail --> rb
    alarmas -.-> dash
    rb -.-> ins
```
