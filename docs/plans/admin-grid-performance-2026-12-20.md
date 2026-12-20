# Načítání velkých tabulek v administraci

## Rozsah a cíle

Absolventský Velehrad 2025 měl při měření 559 objednávek a 559 vstupenek. Databázové požadavky trvaly 1,00-1,33 s pro objednávky, 1,65-1,97 s pro vstupenky a 0,81-1,28 s pro 256 položek programu. Objednávky posílaly 1,44 MB JSON včetně plného platebního kontextu. Vstupenky používaly stejný základ s celými objednávkami, platbami a rozšířenými údaji o sezení a vracely 2,60 MB JSON.

Pro ověření měříme 500 a 1 500 řádků v každé tabulce. Součástí vzorku jsou historické ceny, platby, doručení e-mailů a skutečné vazby vstupenek na místa. Posuzujeme čas a velikost celé odpovědi a zachování řádků. Prohlížečové měření má navíc ověřit vykreslování, vyhledávání, filtry a výběr více řádků.

## Změny

1. **Vstupenky.** Načíst stručné údaje pro řádek, historické ceny, stav, kontaktní údaje a vazby potřebné pro zobrazení místa. Zpracovat sezení bez vykreslovacích údajů mapy a plného finančního kontextu. Při načítání cen v klientovi párovat vstupenky podle ID.
2. **Objednávky.** Pro tabulku spočítat zkrácený kontext plateb se stejnými částkami, příznaky akcí, historií jako indikátorem a bankovním varováním. Dialog platby dál používá plný čtecí vstup a operaci ověřuje server proti aktuálním oprávněním. Výpočet stavů e-mailů sleduje skutečné vazby mezi pokusy o doručení a přenáší stav podél každé větve.
3. **Program.** Doplnit index uložených položek podle ID aktivity. Dosavadní primární klíč začíná ID uživatele a při počítání oblíbených položek pro každou aktivitu se prochází celá tabulka. Index zachová stejné počty, pořadí a práva pořadatele.

## Ověření

- Porovnat původní a nový SQL požadavek ve stejné izolované databázi, v jedné transakci zakončené rollbackem. Použít `automation/benchmarks/order_reads.mjs --admin-grids --rows 500` a stejný běh s `--rows 1500` s explicitní starší SQL definicí a novou migrací. Uvést medián a velikost JSON.
- Spustit SQL kontrakty programu, sezení a plateb. Ověřit shodu cen, obsazenosti, tlačítek plateb, omezených rolí a zachování přístupu k detailu. Flutter test přes registrovanou relaci ověřuje 1 500 vstupenek s cenami v obráceném pořadí.
- Po nasazení změřit kliknutí až po připravenou tabulku na srovnatelném ročníku. Pokud po zmenšení odpovědí zůstane pomalé výchozí vykreslení nebo vyhledávání, použít naměřenou časovou osu k rozhodnutí o serverovém stránkování. Serverové řazení, výběr a export musí pracovat se stejnými filtry jako dnešní tabulky.

## Výsledky

Medián databázového čtení v izolované sadě ze tří opakování po zahřátí. Pro měření programu obsahovala tabulka navíc 48 000 uložených aktivit z jiného programu.

| Tabulka | 500 řádků | 1 500 řádků | JSON pro 1 500 řádků |
| --- | ---: | ---: | ---: |
| Objednávky | 231 → 84 ms | 822 → 257 ms | 3,63 → 2,81 MB |
| Vstupenky | 270 → 9 ms | 880 → 30 ms | 3,66 → 1,07 MB |
| Program | 559 → 4 ms | 2 096 → 12 ms | 0,57 MB v obou verzích |

V benchmarku se shodují řádky, historické ceny, příznaky stání, platební částky a stavy doručení. Cílené SQL a Flutter testy prošly včetně oprávnění k párování plateb. Širší Flutter relace má 16 shodných selhání na výchozím zdroji i ve změně. Produkční čas od kliknutí po použitelnou tabulku se stále musí změřit v prohlížeči.
