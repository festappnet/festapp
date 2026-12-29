# Mapa bezpečnostního monitoringu

Podklad je Git `4b1b7c1d296e9475834ef6eb0a9d9dbc531e594e`.
Zdroje jsou kanonický SQL, `database/registry/canonical_mutation_registry.sql`,
`automation/client-sync/canonical-mutation-inventory.json` a registry a
provozní piny v `automation/hetzner-supabase/`.

| Cesta | Rozsah a pozorování | Pokrytí a hranice |
| --- | --- | --- |
| `save_occasion_user_for_edit_internal_v1` | Akce, editace i vytvoření přes Client Sync, stará fasáda prochází stejným příkazem | Audit uložených příznaků práv, audit změny profilu ani služeb se nevytváří. Command replay probíhá před zápisem. |
| `update_unit_user_internal_v1` | Jednotka, `people/unit_user_command.sql` řídí synchronizaci | Audit uložených příznaků. `ensure_unit_membership_internal_v1` vytváří neprivilegované členství. |
| `accept_access_invitation` | Jednotka nebo akce, kanonický akceptační zapisovač | Audit účinné změny při přijetí. Vydání, zrušení a expirace nabídky samy práva nemění. |
| `remove_occasion_user_domain_internal_v1`, `unit_access_deletion.sql` | Akce a jednotka, revokace členství a práv | Audit vybraných revokačních cest. Smazání celé jednotky, akce nebo účtu má samostatné provozní pokrytí. |
| `seed_org_with_admin`, `create_unit_and_assign_manager`, `provision_registration_organizer_unit_v1`, `occasion_setup/finalize.sql` | Provisioning, udělení výchozích práv | Samostatné zapisovače. Nepoužívají audit společného editovacího vlastníka. |
| `gmail_merge_memberships`, duplicita akce, storno a smazání účtu či rozsahu | Přesun, kopie nebo zánik existujícího členství | Provozní evidence nebo odchylka snímku. Krátká změna mezi snímky může uniknout. |
| Import CSV, import z lístků, recepce a zápisy služeb | Akce, členství a profil | Import může vytvořit nebo změnit členství. Neztotožňovat jej s výslovným grantem privilegovaných příznaků. |
| Přímé a servisní SQL, bankovní a platformové role | Sdílený backend nebo jiný vlastník autorizace | pgAudit a omezené snímky až po schválení příslušného rozsahu. Živý odběr a skutečné pokrytí nejsou doložené. |
| GoTrue `auth.audit_log_entries` | Auditní identita aktéra a akce autentizace; událost sama nedokládá historickou roli | Ověřeno proti v2.197.0. Záznam `login` zahrnuje i automatické přihlášení po registraci. `token_refreshed` a `token_revoked` se vyřazují. `factor_in_progress` je nedokončený pokus. `factor_unenrolled` se přijímá pro dříve ověřený faktor. Neúspěšné heslo v laboratoři mělo HTTP 400 bez auditního záznamu s identitou aktéra. Adaptér vyžaduje prefix organizace a odpovídající kanonické UUID. Historická role a změna kontextu jsou výslovně neznámé. |
| SSH, Cloudflare Access, audit účtu a WAF | Oddělené zdroje, odlišný význam a dostupnost | Mimo lokální ingest z živých služeb. WAF blokace znamená pokus. Provozní schválení musí určit pole, odběr, skutečného vlastníka a kvótu. |
| `authorize_authoring_export`, `get_authoring_export_page` | Autorizační kontrola a počet sestavených řádků podle aktéra, akce a datasetu | Audit zahrnuje `orders`, `people`, `feedback` a povolení reportu. `events`, `speakers` a `places` jsou mimo pilotní čítač citlivého výdeje. Úspěšná stránka je samostatný fakt. Bez stabilní identity běhu se shodné požadavky počítají jako dva výdeje. Odmítnutí vyžaduje evidenci mimo zrušenou transakci. |
| Hromadný export lístků, reporty, `get_operator_orders_v1`, běžná čtení účastníků a objednávek | Samostatné exporty nebo read-only RPC a další klienti | Nejsou zástupně měřeny authoring stránkou. Pro měření na hraně je nutné doložit odpovídající výsledek bez změny read-only kontraktu. |
| `webmail_export` a download cesta | Lease, audit webmailu a faktický přenos | Stávající audit lease zůstává samostatný. Lease nelze vykazovat jako stažení. |

Produkční rollout musí určit správce archivu mimo sledovaný host, pohotovost, zástup a správce
výdeje provozních zdrojů. Kapacitu, šifrovanou zálohu, kvóty, retenci a ceny
schvaluje správce konkrétního pilotu po měření špičky. Lokální příjemci,
události a identity jsou syntetické.

Pro porovnání dvou privilegovaných stavů lze pod oprávněním DBA použít
`grant-snapshot.sql` a `compare-snapshots.mjs`. Výstup obsahuje změnu
mezi dvěma časy. Aktéra zápisu a přímé SQL lze určit až z odpovídajícího
ověřeného provozního důkazu. Snímky nepokrývají změny vrácené mezi odběry.

Produkční GoTrue již používá vlastníka `password_verification_attempt_v1`.
Doplňující záznam v tomto hooku pokrývá ověřené i neověřené heslo u vymezených
privilegovaných identit a zachovává rozhodnutí nativního řízení zneužití.
Dokládá stav práv při kontrole hesla. Autentizované změny oprávnění a výdej
dat v korelaci mají svoje samostatné důkazy. GoTrue audit zůstává také
zdrojem událostí s neznámou historickou rolí.

Podepsané odmítnutí authoring exportu přežije SQL rollback v provozním logu.
Relay ověřuje podpis a posouvá kurzor až po potvrzení sběrače. Webmail
zachovává audit vydání lease a doplňuje serverové výsledky streamu a chybějící
objekt. Klientské převzetí celého souboru z těchto záznamů nelze odvodit.
