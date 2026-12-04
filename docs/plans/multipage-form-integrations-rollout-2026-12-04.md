# Stránky formulářů v MCP a HTTP API

Živý regionální OpenAPI manifest na revizi `7cab91435cb060fee1defeaa5ddd3985221f01e1`
nabízí `forms.save` a pořadí polí, ale vstup nemá `pages`,
`client_capabilities` ani `page_id`. V main je tato podpora už součástí
společného katalogu MCP a HTTP API.

1. Použít stávající `forms.inspect` a `forms.save` s kanonickým transakčním
   zápisem, stabilními ID otázek a kontrolou verzí. Vstupy i výstupy obou
   transportů musejí popisovat stejné rozložení formuláře.
2. Ověřit vytvoření stránek a otázky přes HTTP, následné vložení před otázku
   a přesun se stejným ID přes MCP. Porovnat uložený stav v obou rozhraních,
   odmítnutí zastaralého zápisu a opakování totožného příkazu nad izolovaným
   PostgreSQL. Výchozí oprávnění konektorů se řídí jejich současnou registrací
   a souhlasem pořadatele.
3. Přidat příklad do generované OpenAPI reference a do nápovědy MCP.
   Po úspěšných kontrolách přesné revize vydat regionální integrace a nápovědu
   vstupenky.online. Ověřit veřejný manifest, OpenAPI a dostupné MCP nástroje
   v kontextu oprávněného účtu. Zachovat stávající identitu služeb a připojení.
