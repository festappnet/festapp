# Automatické mazání Spamu ve Webmailu

1. Zaznamenat vstup do Spamu při doručení, ručním přesunu i importu. Opakování stejného přesunu čas neprodlouží. Přesun ze Spamu ho vynuluje.
2. Rozšířit stávající dávkové mazání a frontu úklidu příloh o zprávy, které ve Spamu strávily alespoň 30 dní od vstupu i od zapnutí pro danou organizaci. Zprávy ve Spamu při zapnutí tak dostanou celých 30 dní. Použít stávající zámky, ochranu probíhajícího odesílání a účtování velikosti schránky.
3. Ověřit hranici 30 dní, obnovení zprávy, opakování přesunu, izolaci organizací a pravidla Koše v existujícím databázovém testu. Zapsat pravidlo do nápovědy Webmailu.
4. Po sloučení a úspěchu CI na přesné revizi nasadit změnu schématu a funkcí na kanonický backend. Zapnout pouze pro Velehrad (organizace 8) a ověřit aktivační čas a počet zpráv splňujících podmínky mazání při zapnutí. Stávající Worker spouští stejnou dávku každých 20 minut. Vypnutí aktivačního času zastaví další automatická mazání Spamu.

## Seznam zaplacených účastníků

1. Přidat organizací řízenou kontrolu přesné kontaktní adresy z placené přihlášky ve stavu Uhrazeno nebo Odesláno. Přihlášky z minulých akcí jsou součástí stejného dotazu. Částečný index se aktualizuje spolu s objednávkou.
2. Na Workeru ověřit DMARC s odpovídající doménou dřív, než se adresa použije pro kontrolu nebo cache. Ověření sdílí existující požadavek na klasifikaci. Kladné výsledky držet v omezené cache pro konkrétní schránku nejvýše minutu.
3. Ověřit shodu, izolaci, bezplatné a neuhrazené přihlášky, kontrolu DMARC a využití cache. Nasadit nejdřív databázovou migraci, potom sdílený Worker z ověřené větve Velehradu, a zapnout nastavení pouze této organizaci.
