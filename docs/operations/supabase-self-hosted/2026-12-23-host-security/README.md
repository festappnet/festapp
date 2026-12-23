# Produkční aktualizace sdíleného backendu Festapp, 23. prosince 2026

Změna běží na sdíleném backendu `api.festapp.net`. Přesná prováděcí revize
`46f1bf03aa48ca34eda41de790f61406ca48d2db` prošla všemi 13 kontrolami release gate.
Oprava lokální správcovské role byla sloučena schválenou administrátorskou
výjimkou po úspěchu všech 13 kontrol PR #1602. Produkční dry-run prošel před
zahájením servisního okna.

| Součást | Ověřená produkční verze |
| --- | --- |
| Docker Engine a CLI | 29.10.2 |
| containerd | 2.4.3 |
| runc | 1.5.3 |
| Buildx | 0.39.1 |
| Docker Compose | 5.8.1 |
| Caddy | 2.11.9 |
| Supabase Postgres Meta | 1.1.1 |

Caddy běží s digestem
`sha256:9ee998103a2bc0d4392bbe9738b4069da1562d6920b3cd8088cfd098a8270120`.
Postgres Meta běží s digestem
`sha256:75869762c5603482a2ee89708093eb58071b2552670ebe16af7ee18490b8a891`.
Otisk zapečetěného vstupu je
`acc1d6f3125b7976a556cf63a09b94d77854ccceefd03d92b410f1b738cb5d9b`.

V tomto okně byly podle plánu zvoleny Docker, Caddy a Postgres Meta. PostgreSQL
17.12 pokračuje s původním kontejnerem a datovými svazky. Jádro Ubuntu
7.0.0-48 pokračuje bez restartu hostu. Čtyři sledované balíky Kerberos již
měly vydání 1.22.1-2ubuntu4.4. Supavisor 2.9.13, Edge Runtime 1.77.9 a Studio
2026.11.02-sha-a05e7ec zůstaly ve stávajících verzích.

## Průběh

Časy jsou v UTC. Prováděcí jednotka odstartovala ve 21:12:34 v autorizovaném
okně 21:12:30-21:27:30. První zasažený vzorek byl ve 21:12:39. První ze tří
po sobě úspěšných veřejných vzorků byl ve 21:13:58. Pozorovaná nedostupnost
sond Auth, REST a Edge Functions byla 79,35 s. Během uzávěry všechny
zaznamenané odpovědi 503 měly Retry-After a no-store. Během výměny Dockeru
vracela Cloudflare dočasně HTTP 521.

Ověření stavu ve 21:14:31 potvrdilo správné verze, stejný boot ID a datové
svazky, zdravé kontejnery, živý archiv WAL bez chyb a obnovené časovače, cron
i stav e-mailové fronty. Obě veřejné služby MCP vrátily 200 se stejnou
prováděcí revizí. Následná čtecí kontrola potvrdila aktivní e-mailový worker
bez aktuálního alarmu a nula čekajících webhooků.

Kontrolní odečet po 24 hodinách je naplánován na 24. prosince 21:14:31 UTC.
Na výsledek se čeká. Průběžný produkční dohled je aktivní.

Nová šifrovaná fyzická záloha `20261220-032346F_20261223-211524D` prošla
kontrolou archivu. Nezávislá obnova ze vzdáleného úložiště přehrála WAL
do 21:16:32 UTC. Databáze i čtecí REST test prošly v izolované síti za
11,64 s.
