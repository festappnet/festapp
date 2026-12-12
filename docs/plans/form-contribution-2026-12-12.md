# Příspěvek v objednávkovém formuláři

## Nákupní tok

Fair Play Events má po zadání údajů samostatný krok Podpora. U akce Cesta za
kometou se nabídka měnila s cenou košíku. Při 150 Kč byly předvolby 20, 30 a
50 Kč a vlastní posuvník do 100 Kč. Při 300 a 450 Kč byly předvolby 5, 10 a
15 % a vlastní posuvník od 0 do 25 % s krokem 1 %. U procentní varianty byl
předvyplněn příspěvek 10 %. Pozorování končí před odesláním objednávky.
[Nákupní tok akce Cesta za kometou](https://www.fairplay.events/cs/cesta-za-kometou-2026-e408/order/tickets)

Festapp nabídne jedno pole Příspěvek za objednávku. Pořadatel může změnit titulek,
přidat vysvětlení a zapnout Povinné. V editoru stránek může pole umístit i na
samostatný krok. Pole začíná prázdné. Při výběru placených položek jsou k dispozici
předvolby 5 %, 10 % a 15 % z jejich ceny před slevou. Každá zobrazuje vypočtenou
částku v měně objednávky. Rozbalovací posuvník umožňuje změnit procento od 0 do
25 % po jednom procentním bodu. U CZK zaokrouhlujeme výsledky na celé koruny,
při kladné volbě nejméně na 1 Kč. Při změně položek se přepočítají předvolby. Již zadaná
částka zůstává stejná, dokud ji kupující nezmění nebo nepřepne měnu. Přímé zadání je dostupné také u objednávky zdarma. U CZK musí být částka v
celých korunách. V ostatních měnách lze použít desetinnou čárku nebo tečku.
Nepovinný příspěvek lze vynechat. Povinný příspěvek vyžaduje kladnou částku.

## Cena a životní cyklus

1. Editor ukládá typ pole, požadavek na vyplnění a jeho text do definice formuláře.
2. Web i aplikace odesílají částku pod ID pole. Server ověří viditelnou definici,
   měnu objednávky a rozsah do 1 000 000. Pro CZK přijímá celé koruny, u ostatních
   měn nejvýše dvě desetinná místa.
3. Server přičítá příspěvek po slevě a ukládá jeho částku, měnu a titulek do
   objednávky. Příspěvek se započítá do doplatku u objednávky se zálohou.
4. Registrace na čekací listinu příspěvek přeskočí. Výběr proběhne při potvrzení
   nabídnutého místa.
5. Rekapitulace, zákaznický přehled, e-mail, proforma a nákupní měření vycházejí ze
   stejné částky. Částečné storno odečítá položky. Celkové storno ukončuje celou
   objednávku včetně příspěvku podle jejího platebního režimu.

## Ověření

- Ověřit volitelnost, kladnou částku, nulový příspěvek a odmítnutí neplatných hodnot.
- Ověřit jednu částku za objednávku s více položkami, měnu, slevu a platbu zálohy.
- Ověřit lokální průchod registrací na čekací listinu a přijetím nabídky.
- Pokrýt zákaznickou rekapitulaci, doklad, e-mail a měření cílenými regresními testy.
