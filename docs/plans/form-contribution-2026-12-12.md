# Příspěvek v objednávkovém formuláři

## Nákupní tok

Fair Play Events má po zadání údajů samostatný krok Podpora. U akce Cesta za
kometou se nabídka měnila s cenou košíku. Při 150 Kč byly předvolby 20, 30 a
50 Kč a vlastní posuvník do 100 Kč. Při 300 a 450 Kč byly předvolby 5, 10 a 15 % a vlastní posuvník od 0 do
25 % s krokem 1 %. Na značky stupnice se dá přímo kliknout. Text o podpoře
provozu a rozvoje Fair Play Events se mění podle zvolené výše. U procentní
varianty byl předvyplněn příspěvek 10 %. Pozorování končí před odesláním
objednávky.
[Nákupní tok akce Cesta za kometou](https://www.fairplay.events/cs/cesta-za-kometou-2026-e408/order/tickets)

Festapp nabídne jedno pole Příspěvek za objednávku. Pořadatel může změnit titulek,
přidat vysvětlení a zapnout Povinné. V editoru stránek může pole umístit i na
samostatný krok. Pole začíná prázdné. Při výběru placených položek jsou k dispozici
předvolby 5 %, 10 % a 15 % z jejich ceny před slevou. Každá zobrazuje vypočtenou
částku v měně objednávky. Výchozí posuvník umožňuje vybrat od 0 do 20 % po jednom procentním bodu.
Na stupnici jsou značky po pěti procentních bodech. U CZK zaokrouhlujeme výsledky na celé koruny,
při kladné volbě nejméně na 1 Kč. Při změně položek se přepočítají předvolby. Již zadaná
částka zůstává stejná, dokud ji kupující nezmění nebo nepřepne měnu. Přímé zadání je dostupné také u objednávky zdarma. U CZK musí být částka v
celých korunách. V ostatních měnách lze použít desetinnou čárku nebo tečku.
Nepovinný příspěvek lze vynechat. Povinný příspěvek vyžaduje kladnou částku.

## Nastavení volby

Pořadatel může zobrazit předvolby, posuvník nebo obojí. Zvolí procenta z ceny
položek před slevou nebo pevné částky v měně objednávky. Nastaví až šest
předvoleb nebo maximum a krok posuvníku. Ruční zadání povoluje samostatně.
U omezeného výběru server přijme pouze nabízenou částku. Když změna košíku
zruší platnost dřívější volby, kupující částku zvolí znovu. Povinný procentní
příspěvek bez ručního zadání vyžaduje placenou položku. Pole bez vlastního
nastavení používá výchozí předvolby a rozsah do 20 %.

U posuvníku lze zobrazit rychlé předvolby. V režimu samotného posuvníku
musí odpovídat rozsahu i kroku. Kombinovaný režim nabídne také hodnoty mimo
rozsah posuvníku. Výrazná částka nad stupnicí ukazuje zvolený příspěvek.
Pořadatel může doplnit text ke každé předvolbě a obecný účel uvést v popisu
pole. Text předvolby se zobrazí při odpovídající částce. Ruční zadání se otevře
po volbě Vlastní částka. Je-li ruční zadání povolené, pole se otevře také po
potvrzení maxima posuvníku a zobrazí zvolenou částku. Pokud nejsou k dispozici
předvolby ani posuvník, povolený vstup je viditelný rovnou.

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
