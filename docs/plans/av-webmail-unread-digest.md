# AV Pošta - připomenutí nepřečtených zpráv

V nastavení kterékoli schránky může uživatel vypnout e-mailový souhrn pro
všechny své schránky v organizaci. Výchozí volba je zapnutá i pro stávající
uživatele. Mobilní oznámení zůstávají nezávislá.

## Časování a výběr zpráv

Správce organizace nastavuje v Poště dva celočíselné údaje ve webmail_settings.
Oba přijímají 24-168 hodin. Výchozí digest_age_hours je 48 a digest_interval_hours
je 24. Osobní nastavení dovoluje jen přihlášení nebo odhlášení. Změny pravidel
se kontrolují znovu před expedicí.

- Od aktivace zapisuje pouze živý příjem identifikátory zprávy a tehdejších
  čtenářů. Import, duplikáty, rozpoznaná automatická pošta a zprávy mimo
  Doručenou se vynechají. Rozhoduje osobní příznak přečtení a aktuální přístup.
  Odhlášení zneplatní i čekající zprávy. Opětovné přihlášení začíná novým příjmem.
- Minutová úloha recover_email_delivery zamkne nejvýše deset profilů čtenářů.
  Pro každý zpracuje nejvýše 250 záznamů a vytvoří jediný záměr ve společné
  frontě email_messages. Zbývající počkají na další období. Záznamy starší
  než 21 dní se přeskočí a odstraňují po 500. Souhrn expiruje po 12 hodinách.
- Další souhrn počká alespoň nastavený interval od přijetí předchozího
  poskytovatelem. Nejasný výsledek blokuje další rozesílku. Opakování řídí
  výhradně společná fronta. Po zneplatnění před prvním pokusem lze znovu
  posoudit dosud nepřipomenuté zprávy.
- Souhrn obsahuje počty a odkazy do přihlášené Pošty pro nejvýše 12 schránek
  a počet zbývajících schránek. Bez předmětů, obsahu zpráv, adres původních
  odesílatelů, příloh, kopií, sledování nebo záznamu v Odeslaných.
  Adresáta určí ověřený účet s prefixem organizace a get_user_delivery_email.
  Při převzetí, sestavení i před odesláním se musí shodovat celý souhrn
  s aktuálními právy, doručovací adresou, nastavením a příznaky.

## Samostatná aktivace pouze pro AV

Migrace 20261214125000 nikoho neaktivuje. Po ověření databáze, nové verze
process-email-queue a AV Workeru musí oprávněný provozní krok nejprve potvrdit,
že organizer_order_sender_internal pro jednotku 984 a organizaci 8 stále vrací
ověřený výchozí kontakt info@absolventskyvelehrad.cz. Z konfigurace přihlášení
ověřit také adresu https://mail.absolventskyvelehrad.cz. V privátní tabulce
mail.webmail_digest_config nastavit pouze pro tuto organizaci unit_id, ověřené
sender_id, mail_origin a aktuální started_at. Bez odpovídajícího ověřeného
odesílatele se souhrny neodesílají. Společný SES transport kontroluje i doménu,
konfiguraci, limity, potlačení a pauzy. Náhradní odesílatel není povolen.

Při zastavení nastavit started_at na NULL. Nová aktivace nastaví nový začátek
bez dohánění historie. Před aktivací ověřit na syntetických datech hraniční čas,
osobní přečtení, dvě schránky, odhlášení, odebrání práv, opakovaný běh,
zpoždění fronty, odmítnutí náhradní adresy a ověřit nastavení v prohlížeči.
