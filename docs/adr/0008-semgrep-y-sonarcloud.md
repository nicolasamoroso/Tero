# ADR 0008: Semgrep para seguridad y SonarCloud para calidad

Estado: aceptada

## Contexto
La consigna pide integrar análisis estático de código en el pipeline, definir umbrales de calidad que actúen como quality gate y elaborar un informe con hallazgos y recomendaciones. Además pide al menos una herramienta de SAST. El código está en tres lenguajes (Go, Node.js/TypeScript y Python) y el plan gratuito de SonarCloud tiene límites, por ejemplo, el quality gate solo existe en la rama principal y en los pull requests.

## Decisión
Se usan dos herramientas con roles distintos:
- **Semgrep (SAST, seguridad):** corre en cada PR y en cada push a `develop` y `main`, con los conjuntos de reglas `p/default`, `p/owasp-top-ten` y `p/secrets`. Falla el job con hallazgos de severidad `ERROR`. La imagen está fijada por digest, así que el resultado no cambia por una versión nueva, y el reporte JSON y SARIF se guarda como artefacto por 30 días.
- **SonarCloud (calidad):** corre en cada PR a `develop` y `main`, y en cada push a `main`. Mide cobertura, duplicación y code smells del código nuevo. El quality gate exige, sobre el código nuevo, cobertura de al menos 80 %, duplicación de a lo sumo 3 %, calificación A en seguridad y en confiabilidad, y el 100 % de los Security Hotspots revisados, y bloquea el PR (`sonar.qualitygate.wait=true`). Para tener la cobertura completa se ejecutan los tests de los cuatro servicios que los tienen, no solo los que cambiaron.

El análisis de dependencias (Trivy fs) y la detección de secretos (Gitleaks) son controles aparte, con su propio job.

## Alternativas consideradas
- **Solo SonarCloud:** simplifica, pero se pierde un escaneo de seguridad dedicado que corre sin cuenta ni token y que se puede fijar por digest.
- **Solo Semgrep:** no mide cobertura ni duplicación ni ofrece un quality gate por umbrales.
- **SonarQube propio:** exige un servidor que mantener. Descartada por costo y por el plazo.
- **Una herramienta por lenguaje (gosec, Bandit y ESLint):** tres configuraciones y tres reportes distintos.

## Consecuencias
- Hay dos reportes que revisar, pero cada uno responde a una pregunta distinta: ¿es inseguro? y ¿es mantenible y está probado?
- Semgrep bloquea solo los hallazgos `ERROR`; los de menor severidad quedan en el reporte sin frenar el PR.
- En el plan gratuito de SonarCloud no hay quality gate en los push a `develop`: el gate se aplica en el PR, antes de mergear.
- El primer análisis de `main` falló justamente por las condiciones de seguridad, confiabilidad y hotspots, no por la cobertura; se corrigieron los hallazgos en DEV-54 y el gate pasó.
- ui y admin no tienen tests, así que su cobertura no se mide. Los archivos de arranque (`main.go`), la infraestructura y el logger de ui y admin están excluidos de la cobertura (`sonar.coverage.exclusions`), y los de logging de la duplicación (`sonar.cpd.exclusions`). Son excepciones explícitas y versionadas en `sonar-project.properties`.
- Sonar necesita el secret `SONAR_TOKEN`: los PRs de origen externo o de bots que no reciben secrets no pueden ejecutarlo.
