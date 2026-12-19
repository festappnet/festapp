# Konverzace a stav Odpovězeno ve Festapp Mail

[Issue #1490](https://github.com/festappnet/festapp/issues/1490)

## Zjištění

- Gmail na webu, Androidu a iOS zobrazuje konverzaci od nejstarší zprávy. Při změně předmětu nebo po překročení 100 zpráv začíná nové vlákno. Gmail API při explicitním zařazení do vlákna vyžaduje odpovídající předmět a hlavičky odpovědi. Jeden předmět může mít více samostatných konverzací. [Web](https://support.google.com/mail/answer/5900?co=GENIE.Platform%3DDesktop&hl=en), [Android](https://support.google.com/mail/answer/5900?co=GENIE.Platform%3DAndroid&hl=en), [iOS](https://support.google.com/mail/answer/5900?co=GENIE.Platform%3DiOS&hl=en), [Gmail API](https://developers.google.com/workspace/gmail/api/guides/threads)
- Výchozí doručená pošta v Gmailu řadí podle příchodu zpráv. Komunita popisuje posun vlákna po vlastní odpovědi a šipku u zodpovězené zprávy při vypnutých konverzacích. Chování po odeslání a mobilní indikátor zatím nemáme ověřené řízeným pokusem. [Výchozí řazení](https://support.google.com/mail/answer/9259955?hl=en), [Posun po odeslání](https://support.google.com/mail/thread/198083257/when-i-send-an-email-in-a-thread-it-move-the-conversation-to-the-top-of-my-inbox?hl=en), [Šipka odpovědi](https://support.google.com/mail/thread/192341077/reply-sent-marker-missing-from-inbox?hl=en)
- Festapp používá skutečné odkazy v hlavičkách RFC a u importů i identifikátor vlákna z Gmailu. Dnes stránkuje jednotlivé zprávy i v Doručené poště a zobrazuje nejnovější zprávu nahoře v otevřeném vlákně. Příchozí zpráva se může připojit k vláknu i se změněným předmětem. Konkrétní původně hlášenou konverzaci potřebujeme ověřit na anonymizovaných hlavičkách.

## Provedení

1. U nových příchozích odpovědí použít přímého rodiče z In-Reply-To a pak nejbližšího známého předka z References. Vyžadovat shodný normalizovaný předmět. Zachovat vazbu na identifikátor Amazon SES a důvěryhodné identifikátory vláken z importu. Existující vlákna zpětně nepřepočítávat. Limit 100 zpráv ponechat mimo tuto změnu.
2. V Doručené poště seskupit před stránkováním. Řádek zastupuje nejnovější odpovídající příchozí zprávu. Datum a pozici určuje nejnovější příchozí zpráva ve vlákně. Odeslání aktualizuje indikátor odpovědi. Nepřečtený vzhled značí alespoň jednu nepřečtenou zprávu odpovídající filtru. Počítadlo schránky dál počítá nepřečtené zprávy. Hromadný výběr, hvězdička a přesun se vztahují k zobrazené zprávě. Vyhledávání a offline úložiště dál pracují s jednotlivými zprávami.
3. Přidat šipku s textem Odpovězeno do řádku i k příslušné zprávě v detailu. Stav patří konkrétní zprávě a celé schránce. Vzniká po potvrzení odeslání alespoň jednomu příjemci ruční odpovědi. Koncept, čekající či neúspěšné odeslání a automatická odpověď stav nevytvoří. Nový příchozí dotaz bez vlastní odpovědi dostane samostatný stav.
4. V otevřeném vlákně zobrazit zprávy chronologicky a čerstvě odeslanou odpověď přidat na konec. Použít stejné rozhraní v desktopovém Mailu i v mobilním online zobrazení Festapp. Doplnit českou a anglickou nápovědu.
5. Ověřit více odesílatelů ve stejném vlákně, dva nezávislé e-maily se stejným předmětem, změnu předmětu, posun po příchozí zprávě, zachování pozice po odeslání, stránkování, sdílené přečtení a stavy odesílání. Pro řízené srovnání s Gmailem použít dvě testovací konverzace A a B. Po příchodu B odpovědět v A a potom do A přijmout další odpověď. Na webu, Androidu a iOS zaznamenat pořadí řádků, čas A, rozbalenou zprávu a viditelnost indikátoru.

## Lokální ověření

Databázové testy používají dvě nezávislé zprávy se stejným předmětem, skutečnou cestu příchozí pošty přes Message-ID přepsaný službou SES a dalšího odesílatele. Ověřují jednu položku na vlákno před stránkováním, data řádků, stabilní pořadí po odeslání a posun při přijetí a sdílené nepřečtení. Kontrolují také koncept, čekající odeslání, trvalé selhání a automatickou odpověď.

Kanonické prohlížečové scénáře prošly na desktopu i v mobilní šířce. Ověřují chronologické vykreslení, zprávu čekající na odeslání bez indikátoru, indikátor po potvrzení SES v detailu i v seznamu a použití režimu konverzací v doručené poště.

Řízené srovnání v přihlášeném Gmailu vyžaduje testovací schránky na webu, Androidu a iOS. K ověření původního hlášení potřebujeme anonymizovanou posloupnost zpráv s předměty, účastníky a hlavičkami Message-ID, In-Reply-To a References.

## Druhá kontrola Gmailu

V anonymizovaném vzorku devíti skutečných vláken z Gmailu měla všechna časově vzestupné pořadí podle interního času Gmailu. Osm obsahovalo odpověď propojenou hlavičkami a více odesílatelů. V pěti vláknech zůstala starší zpráva v Inboxu a poslední odeslaná odpověď měla pouze odeslané umístění mimo Inbox. Toto pozorování dokládá členství ve vlákně a ve složce. K ověření pořadí a času řádku je potřeba přímo zobrazení Doručené pošty.

Ve veřejných hlášeních se efekt vlastní odpovědi liší. Jedno popisuje posun na začátek Inboxu, další ponechání na pozici poslední příchozí zprávy. Řízený pokus se dvěma vlákny a kontrolou štítků každé zprávy je proto stále potřeba. [Příklad posunu](https://support.google.com/mail/thread/198083257/when-i-send-an-email-in-a-thread-it-move-the-conversation-to-the-top-of-my-inbox?hl=en), [Příklad zachování pozice](https://www.reddit.com/r/GMail/comments/1icl0fe/)

Kontrolovaný pokus v Gmailu použil výhradně interní zkušební adresy. A dorazilo v 14:22:38 a B v 14:22:44. Odpověď v A v 14:23:34 zůstala ve stejném vlákně. Po odebrání štítku Inbox ze samotné odpovědi vrátil dotaz na zprávy v Inboxu dál pořadí B, A se stejnými časy. Dvě samostatné zprávy se stejným předmětem a různými adresními aliasy získaly samostatná vlákna. Odpověď do prvního z těchto vláken se štítkem Inbox se ocitla v seznamu zpráv před druhým vláknem. Časy jsou místní pro Prahu.

Ve webovém Gmailu otevřely přímé odkazy obě konverzace. A zobrazilo zprávy v pořadí 14:22 a 14:23, B jednu zprávu v 14:22. Řádky A a B se nepodařilo oba zobrazit v prohlížených kartách Inboxu, takže jejich vzájemné pořadí v grafickém seznamu zůstává bez přímého ověření. Festapp používá nejnovější příchozí zprávu jako rozhodující pro datum a pozici řádku podle dokumentovaného výchozího řazení a výsledku kontrolovaného pokusu přes Gmail API. Odeslání aktualizuje indikátor a přidá odpověď do otevřeného vlákna.

## Potvrzení ve výchozí Doručené poště

Nový kontrolovaný pokus v testovací schránce vytvořil dvě oddělené
konverzace A a B se stejným předmětem. Hlavičky odpovědi A2 odkazovaly na
A1 a Gmail ji přidal do konverzace A. Po odebrání štítku Inbox pouze ze
zprávy A2 zůstala v běžné kartě Primární konverzace B nad A. Vyhledávání
`in:inbox` přitom zobrazilo A nad B. Pro pořadí ve Festappu je rozhodující
běžná Doručená pošta.

Když další testovací odpověď A3 přišla do Inboxu, konverzace A se přesunula
nad B a její zobrazený čas se změnil z 21:20 na 21:21. V detailu byly tři
zprávy od nejstarší po nejnovější. Zprávy se dvěma různými odesílateli
pokrývá databázový test Festappu. Desktopový a mobilní scénář Festappu
prošel v prohlížeči. Pro uzavření issue bylo schváleno simulované ověření.
