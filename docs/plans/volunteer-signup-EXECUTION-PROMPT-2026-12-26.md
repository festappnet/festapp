# Realizace přihlašování na dobrovolnické směny

Pracujte z aktuálního `origin/main` v samostatném Festapp task worktree. Před editací přečtěte celé `docs/plans/volunteer-signup-plan-2026-12-26.md`, `AGENTS.md`, `CLAUDE.md` a `docs/architecture/ai_context.md`. Respektujte `verification: standard`. Zohledněte změny od revize `4253c674c1584dfdd0ecbe19a34101ef82379183` a aktualizujte plán, pokud se změnila jeho ověřená východiska.

Po potvrzení produktových voleb implementujte vlny podle schváleného rozsahu. Veškeré nastavení a správa organizátora zůstávají ve stávající Flutter administraci Dobrovolníci. Tabulka sdílí pracovní plán s časovou osou. Veřejný HTML web client slouží dobrovolníkům k výběru a správě vlastních směn. Potvrzený termín se zobrazí v osobním rozpisu. Obtížnost a body vlastní server. Bodový cíl realizujte v samostatné vlně, pokud je v potvrzeném rozsahu. Rozpracovaný koncept zůstává neveřejný. Přihlášky přežijí historii, opakování příkazu i nekompatibilní vstup.

Použijte kanonické cílené kontroly z `CONTRIBUTING.md` a `automation/ci/checks.json`, izolovaná data, skutečně registrované testy a nejvýš jeden Flutter proces s `--concurrency=1`. Ověřte inventář, dvě souběžné transakce a akceptační průchod ze schváleného plánu. Zachovejte jednu autoritu definic, jednu autoritu přihlášek a stávající osobní rozpis. Každý krok udržte malý a vratný.

Závěrem uveďte povolený rozsah, implementované vlny, přesnou revizi, výsledky kontrol a měření. Produkční migrace a nasazení vyžadují samostatnou autorizaci.
