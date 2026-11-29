# ADR 0009: El tag de la imagen es el SHA del commit, y el rollback se hace a una versión anterior

Estado: aceptada

## Contexto
Hay que poder responder siempre qué código corre en cada ambiente, desplegar en test y en prod exactamente lo mismo que se probó en dev, y volver atrás rápido si una versión falla. Un tag como `latest` es mutable: no dice qué commit contiene y no permite volver a una versión anterior.

## Decisión
- Cada imagen se publica en ECR con el **SHA corto (7 caracteres) del commit** de `develop`. Los repositorios de ECR son `IMMUTABLE`: un tag publicado no se puede pisar. Un tag `v*` agrega además el semver de la release.
- La imagen se construye **una sola vez**, en `develop`. La promoción a test y a prod despliega ese mismo SHA sin reconstruir, y los gates verifican que las seis imágenes existan en ECR.
- Cada task recibe `APP_VERSION` con el SHA. Después de un deploy, el CD espera a que los servicios queden estables y verifica que todos corran ese SHA.
- ECR conserva las últimas 30 imágenes por repositorio, y las que quedan sin tag se borran al día.
- **Rollback:**
  1. *Automático:* el circuit breaker de ECS vuelve a la versión anterior si las tasks nuevas no arrancan, y el job del CD falla en la verificación.
  2. *A una versión que sí arrancó:* se revierte el commit en `develop` (el CD despliega el revert), o se aplica a mano `terraform apply -var image_tag=<sha anterior>`. La imagen anterior sigue en ECR mientras esté entre las últimas 30.

## Alternativas consideradas
- **`latest`:** mutable, no dice qué corre y no permite volver atrás. Descartada.
- **Número de build:** no se puede relacionar con un commit sin consultar el CI.
- **Solo semver:** obliga a decidir una versión en cada deploy. Se agrega solo en las releases.
- **Digest de la imagen:** es inmutable, pero ilegible y difícil de usar en un comando o en una conversación.

## Consecuencias
- Cada ambiente se puede trazar de punta a punta: commit, imagen, task definition y versión que corre.
- Dev, test y prod ejecutan la misma imagen, así que lo probado es lo desplegado.
- El rollback manual depende de que la imagen siga en ECR: pasadas 30 versiones más, ya no está disponible.
- Un rollback con `-var image_tag=<sha anterior>` es inmediato, pero temporal: el próximo merge a `develop` despliega de nuevo la versión nueva. Para que sea definitivo hay que revertir el commit en git, que es más lento (reconstruye la imagen) pero queda registrado.
- Como los tags son inmutables, reconstruir un commit ya publicado no pisa nada: el CD detecta que la imagen existe y la reutiliza.
