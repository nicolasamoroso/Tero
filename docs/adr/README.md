# Architecture Decision Records

Decisiones de diseño del proyecto, con el formato: contexto, decisión, alternativas consideradas y consecuencias.

| ADR | Decisión |
|--|--|
| [0001](0001-sin-nat-gateway.md) | Sin NAT Gateway: tasks de Fargate en subnets públicas (costo contra aislamiento) |
| [0002](0002-servicios-administrados-para-datos.md) | RDS y ElastiCache en lugar de Postgres y Redis en contenedores |
| [0003](0003-alb-solo-http.md) | ALB solo HTTP, con el panel de admin restringido por IP |
| [0004](0004-ecs-fargate-en-lugar-de-eks.md) | ECS Fargate en lugar de EKS |
| [0005](0005-git-flow-simplificado.md) | Git Flow simplificado (feature, develop, release y main) |
| [0006](0006-monorepo.md) | Un solo repositorio para servicios, infraestructura y documentación |
| [0007](0007-secrets-manager-y-secretos-fuera-del-state.md) | Secrets Manager, con los secretos fuera del código y del state |
| [0008](0008-semgrep-y-sonarcloud.md) | Semgrep para seguridad y SonarCloud para calidad |
| [0009](0009-tag-de-imagen-igual-al-sha-y-rollback.md) | Tag de la imagen igual al SHA y rollback a una versión anterior |

Para agregar una decisión: copiar el formato de cualquiera de las anteriores, numerarla con el siguiente número libre y sumarla a esta tabla.
