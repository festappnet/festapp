import { assertEquals, assertExists, assertStringIncludes } from "jsr:@std/assert@1";

Deno.test("actual send-email handler preserves automatic identity, explicit resend and authorization", async () => {
  const environment = { SUPABASE_URL: "https://cancellation-handler.invalid", SUPABASE_ANON_KEY: "fixture", SUPABASE_SERVICE_ROLE_KEY: "fixture" };
  const previous = Object.fromEntries(Object.keys(environment).map(k => [k,Deno.env.get(k)]));
  const originalServe=Deno.serve, originalFetch=globalThis.fetch;
  let handler: ((request:Request)=>Promise<Response>) | undefined;
  const queued: Record<string,unknown>[]=[];
  let editor=true, state="accepted";
  let scenario = "pay", wrapperAvailable = true, inlineQr = true, detailedSettlement = true;
  const unexpected: string[] = [];
  const json=(data:unknown)=>Response.json(data);
  globalThis.fetch=async(input,init)=>{
    const url=new URL(input instanceof Request?input.url:String(input));
    if(url.hostname!=="cancellation-handler.invalid") throw new Error("Unexpected external request");
    if(url.pathname==="/auth/v1/user") return json({id:"00000000-0000-4000-8000-000000000001",aud:"authenticated",email:"fixture@example.invalid"});
    if(url.pathname.endsWith("/get_account_assurance_v1")) return json("allowed");
    if(url.pathname.endsWith("/can_write_orders")) return json(editor);
    const args=JSON.parse(String(init?.body??"{}"));
    if (url.pathname.endsWith("/preview_cancellation_settlement")) {
      assertEquals(new Headers(init?.headers).get("authorization"),"Bearer fixture");
      if (scenario==="unavailable") return json({fingerprint:"current"});
      assertEquals(args,{p_order:42,p_input:{reason:"withdrawal"},p_case:null});
      return json({fingerprint:"current",invoiceWaitsForAccounting:scenario==="pay",emailSender:"organizer@example.invalid",
        emailRecipient:scenario==="missing"?null:"buyer@example.invalid",
        emailSnapshot:{revision:1,full:true,ticketCount:1,balance:scenario==="zero"?0:500,
          fee:scenario==="zero"?0:500,paid:0,returned:0,pending:0,directionBlocked:false,
          band:{method:"fixed",value:500,currency:"CZK",per:"order"},
          invoiceReview:scenario==="invoice",currency:"CZK",originalCurrency:"EUR",originalPrice:40,
          dueOn:"2026-12-29",payment:scenario==="pay"?{amount:20,currency:"EUR",
            account:"CZ6508000000192000145399",creditor:"Klub"}:null}});
    }
    if (url.pathname.endsWith("/get_email_template_and_wrapper")) {
      assertEquals(args,{p_code:"TICKET_ORDER_STORNO",p_context:{organization:1,unit:2,occasion:12}});
      return json({template:{id:7,subject:"Storno {{orderSymbol}}",
        html:"<p>Text pořadatele</p>{{orderCommunication}}" +
          (detailedSettlement ? "{{cancellationSettlement}}" : "") + "{{order_overview_button}}"},
        wrapper:wrapperAvailable?{html:'<section><img src="https://img.festapp.net/images/klub.webp">{{content}}<p>Patička</p></section>'}:null});
    }
    if(url.pathname.endsWith("/get_order_details_for_email")) return json({code:200,data:{
      occasion:{id:12,organization:1,unit:2,title:"Podzimní ples"},
      form_data:{show_payment_qr_in_email:inlineQr},
      order:{form:1,order_symbol:"A123",data:{email:"buyer@example.invalid"}}}});
    if(url.pathname.endsWith("/is_demo_occasion")) return json(false);
    if(url.pathname.endsWith("/enqueue_order_email")){queued.push(args);return json({message_id:"fixture-message"});}
    if(url.pathname.endsWith("/get_internal_email_state")) return json(state);
    unexpected.push(url.pathname);
    throw new Error(`Unexpected fixture route ${url.pathname}`);
  };
  Deno.serve=((first:unknown)=>{handler=first as typeof handler;return {finished:Promise.resolve(),shutdown:()=>Promise.resolve(),ref(){},unref(){}} as unknown as Deno.HttpServer;}) as typeof Deno.serve;
  try {
    for(const [k,v] of Object.entries(environment)) Deno.env.set(k,v);
    await import("./index.ts?cancellation-handler-fixture");assertExists(handler);
    const request=(requestId?:string)=>new Request("https://cancellation-handler.invalid",{method:"POST",headers:{Authorization:"Bearer fixture"},body:JSON.stringify({code:"TICKET_ORDER_STORNO",data:{orderId:42},...(requestId?{requestId}:{})})});
    const preview=(fingerprint="current")=>new Request("https://cancellation-handler.invalid",{
      method:"POST",headers:{Authorization:"Bearer fixture"},body:JSON.stringify({
        action:"previewCancellation",orderId:42,input:{reason:"withdrawal"},fingerprint,
        requestSecret:"ignored",processQueue:true,recipient:"wrong@example.invalid",
        cancellationSettlement:{payment:{variableSymbol:12345}},
      })});
    const noAuth=preview();
    noAuth.headers.delete("Authorization");
    assertEquals((await handler(noAuth)).status,401);
    const malformed=new Request(preview(),{body:JSON.stringify({action:"previewCancellation",orderId:42})});
    assertEquals((await handler(malformed)).status,400);
    scenario="unavailable";
    assertEquals((await handler(preview())).status,403);
    scenario="pay";
    assertEquals((await handler(preview("stale"))).status,409);
    for (scenario of ["pay","zero","invoice","missing"]) {
      const response=await handler(preview());
      assertEquals(response.status,200);
      const message=await response.json();
      if (scenario==="missing") {assertEquals(message,{skipped:true});continue;}
      assertEquals(message.from,"organizer@example.invalid");
      assertEquals(message.to,"buyer@example.invalid");
      assertEquals(message.subject,"Storno A123");
      assertStringIncludes(message.wrapper,"https://img.festapp.net/images/klub.webp");
      for(const value of ["Text pořadatele","Patička","https://preview.invalid/order"]) assertStringIncludes(message.html,value);
      assertEquals(message.pendingReference,scenario==="pay");
      assertEquals(message.pendingInvoice,scenario==="pay");
      for(const value of ["20 EUR","CZ65 0800","29. 12. 2026","Přidělíme při potvrzení storna"]) {
        assertEquals(message.html.replace(/<[^>]+>/g,"").includes(value),scenario==="pay",value);
      }
      assertEquals(message.html.includes("Platební údaje obdržíte společně s dokladem"),scenario==="invoice");
      assertEquals(message.html.includes("Vyúčtování storna"),scenario!=="zero");
      assertEquals(/12345|#pay=|undefined/.test(message.html),false);
      if (scenario === "pay") {
        assertEquals(message.inlineImages.length, 1);
        assertStringIncludes(message.html, `src="cid:${message.inlineImages[0].contentId}"`);
        assertStringIncludes(message.inlineImages[0].content, "iVBORw0KGgo");
      } else {
        assertEquals(message.inlineImages, []);
      }
      assertEquals(message.attachments,undefined);
    }
    scenario="pay";
    detailedSettlement=false;
    const customPreview=await (await handler(preview())).json();
    assertEquals(customPreview.html.includes("Vyúčtování storna"),false);
    assertStringIncludes(customPreview.html,"Text pořadatele");
    assertStringIncludes(customPreview.html,"500 CZK");
    assertStringIncludes(customPreview.html,"20 EUR");
    assertEquals(customPreview.inlineImages.length,1);
    detailedSettlement=true;
    inlineQr=false;
    const attachmentPreview=await (await handler(preview())).json();
    assertEquals(attachmentPreview.inlineImages, []);
    assertStringIncludes(attachmentPreview.html, "Platební QR kód najdete v příloze.");
    inlineQr=true;
    scenario="zero";
    wrapperAvailable=false;
    const fallback=await (await handler(preview())).json();
    assertEquals(fallback.wrapper,null);
    assertStringIncludes(fallback.html,'style="padding: 0 24px;"');
    assertStringIncludes(fallback.html,"Text pořadatele");
    assertEquals(fallback.html.includes("Patička"),false);
    scenario="pay";
    editor=false;
    assertEquals((await handler(preview())).status,403);
    editor=true;
    assertEquals(queued.length,0);
    assertEquals(unexpected,[]);
    assertEquals((await handler(request())).status,200);
    assertEquals(queued[0].p_request,undefined);
    assertEquals(queued[0].p_data,{order_id:42,requested_by:"00000000-0000-4000-8000-000000000001"});
    state="expired";assertEquals((await handler(request())).status,503);
    assertEquals(queued[1],queued[0]);
    state="accepted";assertEquals((await handler(request("explicit-resend"))).status,200);
    assertEquals(queued[2].p_request,"manual:explicit-resend");
    editor=false;assertEquals((await handler(request())).status,403);assertEquals(queued.length,3);
  } finally {
    globalThis.fetch=originalFetch;Deno.serve=originalServe;
    for(const [k,v] of Object.entries(previous)) {if(v===undefined) Deno.env.delete(k);else Deno.env.set(k,v);}
  }
});
