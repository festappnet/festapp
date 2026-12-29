# Ukládání formuláře a platební připomínky

## Bod 3. Změna kapacity končí chybou

U formuláře „Účastník_na místě“ Petr popsal dvě rychlé změny kapacity. Klient zobrazil `PostgrestException` s kódem `PT429`, zprávou `abuse_limit_exceeded`, pravidlem `email.transactional.recipient.burst` a čekáním 44 sekund.

Uložení formuláře po každé změně volalo `queue_payment_reminders` pro celou akci. Plánovač rušil dosud neodeslané připomínky, zvyšoval verzi připomínky na platbě a zakládal nové položky ve frontě. Příjemce tak čerpal limit i při změně kapacity jiného formuláře. Výjimka z fronty přerušila transakci uložení. Na původním SQL byla chyba reprodukována přes `update_form_client_sync_v1` pod rolí pořadatele s vyčerpaným limitem testovacího příjemce.

1. Určit účinné nastavení na jednom místě. Plánovač i ukládání používají stejný výpočet děděného předstihu a termínu doplatku. U formuláře se navíc porovnává dostupnost bankovního převodu.
2. Vybrat dotčené platby až po porovnání původního a uloženého nastavení. Stejná účinná hodnota, úprava kapacity nebo názvu ponechá čekající připomínky i jejich verzi. Výchozí předstih akce se projeví jen tam, kde výslednou hodnotu opravdu změní. Posun začátku akce nebo termínu doplatku ovlivní jen příslušné zálohové platby.
3. Přepočet dál provádí jeden plánovač. Verzi určuje platba a všechny objednávky se sdílenou platbou se zpracují společně. Změny splatnosti, založení objednávky a změny stavu platby používají stejný plánovač pro konkrétní platbu. Limity zůstávají součástí společné e-mailové fronty.
4. Ověřit dvě rychlá uložení přes skutečné RPC, ekvivalentní přepsání děděné hodnoty, změny nastavení sousedního formuláře, změnu zděděného předstihu akce a zachování vlastního nastavení formuláře. Ověřit i stávající scénáře záloh, doplatků a změn splatnosti.

## Bod 2. Nová splatnost po změně objednávky

Původní kód po změně položek přepočítal cenu a u novějších objednávek ponechal uložený termín. U běžné objednávky po splatnosti proto přehled dál ukazoval zůstatek, ale účet, variabilní symbol a QR kód společná brána skryla.

Po změně položek se k běžící splatnosti bankovního zůstatku přičte celá lhůta nastavená ve formuláři nebo zděděná z akce. U prošlé splatnosti se celá lhůta počítá od uložení. Jedno uložení prodlouží termín jednou i při úpravě více položek. Uložení zachová platební účet a referenci. Přehled a aktualizační e-mail čtou stejný uložený termín i novou částku. Pouhé odeslání e-mailu termín neposouvá.

Stejný výpočet používá změna produktů, vstupenek, míst a příspěvku včetně částečného storna. Hotovost, platební brány a objednávky bez splatnosti používají své stávající režimy. Po uhrazení zálohy dál platí samostatný termín doplatku. Bez zůstatku nová splatnost nevzniká. Připomínky se aktualizují po uložení termínu.

## Nasazení

Oprava je připravená jako dopředná SQL migrace. Při nasazení použít standardní postup pro produkční databázi, potom na testovacím formuláři dvakrát uložit změnu kapacity a ověřit, že ukládání ani neplánuje nové platební připomínky, ani nepřepisuje čekající. Oprava nevyžaduje zpětný přepočet připomínek.
