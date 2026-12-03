# Převod a přeprodej vstupenek v samoobsluze

Implementace v samostatné větvi, 2. prosince 2026. Výchozí main je `1e0500a003fa58c167a75fa5bd246f63c38c8ec3`.

## Potvrzené zadání

- V přehledu objednávky navázat na zákaznickou samoobsluhu storna. Kupující
  vybere konkrétní vstupenku a zvolí předání zdarma nebo přeprodej.
- U přeprodeje přijímá peníze pořadatel. Bankovní platba může být bez poplatku
  pro kupujícího. U platby kartou se náklad na Stripe odečítá z výplaty
  prodávajícího. Kupující zaplatí nabídkovou cenu a pořadatel použije
  srážku k pokrytí poplatku.
- Pořadatel vyplácí prodávajícího u obou platebních metod. Správce příslušného
  bankovního účtu dostane úkol a upozornění. Použije stejnou obslužnou cestu
  jako u bankovního vrácení peněz.
- Po ověřeném převodu původní QR přestane platit a nový držitel dostane vlastní.
  Jedna vstupenka ponechá místo, vazbu na původní nákup i historii odbavení.

## Společná cesta se stornem

1. Rozšířit existující nastavení samoobsluhy, náhled nad konkrétní vstupenkou
   a ověření e-mailem. Způsobilost a oprávnění přepočítat pod stejným pořadím
   zámků před zápisem, potvrzením platby i vydáním vstupenky. Aktivace patří
   pořadateli.
2. Ze společného platebního rozhraní připravit bankovní instrukce k výplatě
   (příjemce, částka, měna a samostatná reference). Účet vybrat a autorizovat
   v rozsahu pořadatele a akce. Pro Stripe se zdrojový účet výplaty určí
   explicitně v nastavení pořadatele. Upozornění svázat s úkolem pro oprávněné
   správce tohoto účtu a doručit existujícím centrem oznámení.
3. Po odchozím pohybu z BankSync ověřit účet, příjemce, částku, měnu a referenci.
   Použít jeden bankovní pohyb nejvýše jednou. Nesoulad zůstává stavem k řešení
   v témže přehledu. Znovuotevření úkolu ani opakovaný webhook nesmí vytvořit
   další platbu nebo další upozornění.
4. Výplatu při přeprodeji evidovat s vlastním účelem. Stávající refund vrací
   peníze původnímu plátci a mění finanční stav objednávky. Výplata prodávajícímu
   vypořádává přeprodej a původní nákup zůstává uhrazený. Obě operace sdílí
   instrukce k převodu, oprávnění, ověření bankovního pohybu a stav úkolu.

## Vstupenka a potvrzení platby

- Oddělit oprávnění stáhnout platný doklad od finančního vlastníka původní
  objednávky. Ochránit všechny cesty, které doklad vydávají z původní objednávky
  včetně opětovného odeslání PDF a Wallet odkazů. Nový držitel dostane přístup
  pouze k převedené vstupence.
- Převod musí být atomický vůči skenu, stornu a dalšímu převodu. Nový QR a
  odvolání starých oprávnění patří do stejného zápisu jako dokončení převodu
  a požadavek na doručení. Pro garantovanou revokaci řešit online ověření za
  podmínek existující scanner policy. Dříve stažená offline kopie musí vypršet
  nebo se obnovit před povolením převodu.
- Bankovní platbu kupujícího ztotožnit samostatnou referencí na účtu
  pořadatele a ověřit příchozí bankovní pohyb. Poplatek v bankovní variantě
  podporuje nulu.
- Stripe platbu vést přes existující účet pořadatele. Sazbu a rozdělení ceny
  mezi výplatu a náklady ukázat prodávajícímu před potvrzením a uložit
  s nabídkou. Vydání vstupenky podmínit ověřeným výsledkem Stripe. Evidovat
  skutečný náklad Stripe pro vypořádání pořadatele. Sazba použitá pro srážku
  a pravidlo pro odchylku od skutečného nákladu patří k nastavení pilotu.
  Stávající Stripe kontrakt ověřuje
  přímou platbu na účet pořadatele a odmítá parametry platformní provize
  nebo přesměrovaného příjemce.
- Při vypršení nabídky obnovit možnost nabídnout vstupenku. Pozdní platbu,
  duplicitní platbu a storno po zaplacení zpracovat jako finanční výjimky
  nad přeprodejem bez druhého vydání vstupenky. Rozhodnutí o vrácení platby
  kupujícímu zohlední, zda už proběhla výplata prodávajícího.

## Ověření před zpřístupněním

Ověřit předání zdarma, oba způsoby úhrady, notifikaci oprávněným příjemcům,
bankovní potvrzení výplaty a oddělení od storna původní objednávky včetně
neměnného místa a účetní historie. Pokrýt souběhy se skenem a stornem,
opakování platebních webhooků, pozdní úhradu, vyměněný QR v PDF i Wallet,
přístup z původního odkazu a odmítnutí správce z jiného účtu. Při ověřování
použít izolovaný účet a testovací platby.

## Vlastníci v kódu

- Samoobsluha, e-mailové ověření a požadavky obsluhy:
  [customer_order_changes](../../database/functions/customer_order_changes/README.md).
- Bankovní instrukce a skutečné odchozí pohyby:
  [platební operace](../../database/functions/payment_providers/operations.sql),
  [ověření bankovního storna](../../database/functions/payment_providers/bank_settlement.sql).
- Příjemci oznámení a oprávnění k účtu:
  [notifikační centrum](../../database/functions/notification_center/README.md),
  [účetní oprávnění](../../database/functions/user_permissions/bank_operations.sql).
- Platnost vstupenky a doručení:
  [odbavení](../../database/functions/scanning/admission.sql),
  [Wallet oprávnění](../../database/functions/ticket_wallet/capabilities.sql),
  [PDF](../../supabase/functions/_shared/ticketDelivery.ts).

## Srovnání poplatků

- TicketSwap u běžného přeprodeje strhává prodávajícímu 5 % a kupujícímu
  připočítává 7 % za službu a 3 % za transakci. Mohou platit minima a
  odlišnosti podle země. U přeprodeje přes pořadatele uvádí 5% srážku
  prodávajícímu a konečnou cenu pro kupujícího.
  [Ceník TicketSwapu](https://help.ticketswap.com/cs/articles/5123757-kolik-ticketswap-stoji)
- Twickets účtuje vlastní poplatek kupujícímu, obvykle 10-15 %. Prodávajícímu
  může zůstat poplatek zpracovatele platby.
  [Twickets](https://www.twickets.live/en/how-it-works?territory=GB),
  [poplatky prodávajícího](https://support.twickets.live/en/support/solutions/articles/14000067240-what-fees-will-i-incur-as-a-seller-)
- Pro Festapp je výchozí odečet z výplaty. Uvedené sazby slouží
  jako srovnání modelů. Sazba Festappu zatím nebyla stanovena.

## Ověřená implementace

- Nastavení je v samoobsluze formuláře. Pořadatel povolí funkci, vybere
  výplatní účet s BankSync a případně nastaví procentní a pevnou složku
  karetní srážky. Prodávající zvolí způsob předání při tvorbě nabídky.
- Úkol výplaty se zobrazí správci příslušného účtu v centru oznámení.
  V nastavení účtu otevře výplaty, zkopíruje instrukce a zadá převod ve svém
  bankovnictví. Stav se odvodí z odpovídajícího odchozího pohybu.
- QR se při prvním dokončeném převodu změní. Staré PDF ani Wallet doklad
  nepřenesou oprávnění. Převáděná vstupenka vyžaduje online odbavení.
  Starší nativní skener bez důkazu naskenovaného QR ji nepřijme.
- Lokální zkouška použila skutečné webové komponenty, e-mailovou frontu
  v izolovaném prostředí a podepsané testovací pohyby BankSync. Ověřila
  volné předání, bankovní prodej, nové PDF a výplatu. Stripe byl ověřen
  cílenými testy poskytovatele a databázového vypořádání.
