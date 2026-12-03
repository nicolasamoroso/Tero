# ADR 0005: Git Flow simplificado (feature, develop, release y main)

Estado: aceptada

## Contexto
El sistema se despliega en tres ambientes (dev, test y prod) y la consigna pide quality gates entre ambientes: nada se promueve al siguiente si no pasó los controles. Además, lo que llega a prod tiene que ser exactamente lo que ya se probó en los ambientes anteriores, sin reconstruirlo. El equipo es de tres personas y todos los cambios deben revisarse.

## Decisión
- **`feature/*`:** una rama por card, que sale de `develop` y vuelve por pull request. Se mergea con **squash**, con los checks en verde y la aprobación de otra persona que no sea quien hizo el último push.
- **`develop`:** rama de integración. Cada merge dispara el CD: construye las imágenes, las escanea, las sube a ECR y despliega en dev.
- **`release/*`:** se corta desde `develop`. Un push a esta rama promueve a **test** el mismo SHA que ya pasó por `develop`, después de verificar los gates.
- **`main`:** recibe la release con **merge commit, sin squash**, para conservar el SHA de la imagen. Un push a `main` promueve a **prod**, con aprobación manual (`environment: prod`). Los releases llevan un tag `v*`.
- No hay ramas `hotfix/*`: los arreglos de una release se hacen por `develop` y se corta una release nueva.

## Alternativas consideradas
- **GitHub Flow (solo `main`):** es más simple, pero no da un lugar natural para promover entre test y prod ni para congelar una versión candidata.
- **Trunk-based con feature flags:** exige infraestructura de flags y disciplina que no se justifican para este alcance.
- **Un solo flujo con tags para promover:** menos ramas, pero se pierde la regla de protección por rama y la separación clara entre integración y release.

## Consecuencias
- Cada ambiente tiene una rama que lo dispara y reglas de protección propias, y el recorrido de un cambio queda trazado en git.
- Hay más ceremonia que en GitHub Flow: más ramas, más PRs y más pasos para llegar a prod.
- Un commit directo en `release/*` no tiene imagen ni los checks de seguridad, así que los gates lo frenan: los arreglos urgentes también pasan por `develop`, lo que los hace más lentos.
- Usar merge commit en `main` (y no squash) es una regla que hay que recordar: con squash se pierde el SHA original y no hay imagen para ese commit.
