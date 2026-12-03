# ADR 0006: Un solo repositorio (monorepo) para servicios, infraestructura y documentación

Estado: aceptada

## Contexto
La aplicación Tero se entrega en un único repositorio con los seis servicios en `src/` (ui, admin, catalog, carts, orders y checkout, en Node.js, Go y Python). Hay que sumar la infraestructura como código, los pipelines, los tests y la documentación. El equipo es de tres personas y trabaja con un tablero de cards donde un cambio suele tocar más de una cosa a la vez (por ejemplo, un servicio y su alarma).

## Decisión
- Todo vive en un repositorio: `src/<servicio>`, `infra/`, `.github/workflows`, `tests/`, `docs/` y `scripts/`.
- El CI usa filtros por ruta (`paths-filter` y una matriz por servicio) para construir y testear solo los servicios que cambiaron. SonarCloud corre los tests de todos los servicios, para que la cobertura sea completa.
- Cada commit de `develop` produce las imágenes de los seis servicios con el mismo tag (el SHA del commit), de modo que un SHA identifica una versión completa del sistema.
- Las reglas de ramas, los checks obligatorios y los secrets se configuran una sola vez.

## Alternativas consideradas
- **Un repositorio por servicio (polyrepo):** da independencia de versiones y permisos por servicio, pero multiplica pipelines, reglas de protección y configuración por seis, y complica coordinar un cambio que toca varios servicios o la infraestructura. Descartada por el tamaño del equipo y el plazo.
- **Repositorio aparte solo para la infraestructura:** separa responsabilidades, pero el deploy depende de las imágenes que construye el código y habría que sincronizar dos repos.

## Consecuencias
- Un pull request puede cambiar un servicio, su infraestructura, su alarma y su documentación juntos, y se revisa y se mergea como una unidad.
- Los pipelines requieren filtros de ruta para no reconstruir todo en cada cambio, y esos filtros hay que mantenerlos al agregar un servicio.
- Un deploy lleva los seis servicios al mismo SHA, aunque no todos hayan cambiado.
- No se pueden dar permisos distintos por servicio, y el repositorio es público: ningún secreto puede entrar al código (ADR 0007).
