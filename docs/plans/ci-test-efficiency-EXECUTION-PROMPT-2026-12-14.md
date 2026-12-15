# Provedení plánu zrychlení testů

Použij aktuální Festapp větev z PR #1408 a přečti [autoritativní plán](ci-test-efficiency-plan-2026-12-14.md), `AGENTS.md`, `CLAUDE.md` a architektonický kontext. Ověření je standard. Proveď čtyři vlny se zachováním názvů testů, ochrany proti nejisté evidenci a všech povinných jobů.

Měř zvlášť čas dotčených příkazů, úplných jobů a fronty. Pokud se prokáže širší transitive dependency nebo rozdílný scénář, zachovej test a konkrétní fakt zapiš do plánu. Spusť inventář a skutečné exekuční vstupy. Dolož GitHub stav na poslední revizi. Dodrž požadavek na recenzi nebo samostatně autorizovanou administrátorskou výjimku před sloučením.
