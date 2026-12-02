import { authoringPreviewResponse } from "./authoringPreview.ts";
import {
  createUserClient,
  supabaseAdmin,
  getEmailTemplateAndWrapper,
} from "../_shared/supabaseUtil.ts";
import { setupPreviewResponse } from "./setupPreview.ts";
import { authoringContextResponse } from "./authoringContext.ts";
import { loadAuthoringPaymentAccounts } from "./authoringPaymentAccounts.ts";

const _DEFAULT_EMAIL = Deno.env.get("DEFAULT_EMAIL")!;
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

Deno.serve(async (req) => {
  try {
    // Handle CORS preflight
    if (req.method === "OPTIONS") {
      return new Response("ok", { headers: corsHeaders });
    }

    const reqData = await req.json();

    if (reqData.action === 'setupPreview') {
      if(req.method!=='POST')return Response.json({error:'Method not allowed'},{status:405,headers:corsHeaders});
      return await setupPreviewResponse(reqData,req.headers.get('Authorization')||'',{
        senderAddress:_DEFAULT_EMAIL||'',resolve:getEmailTemplateAndWrapper,
        draft:async(auth,id,bytes)=>{
          const client=createUserClient(auth);
          const admitted=await client.rpc('admit_occasion_setup_blueprint_resources_v1',{p_draft:id,p_bytes:bytes});
          if(admitted.error)return null;
          const {data,error}=await client.rpc('get_occasion_setup_draft',{p_id:id});
          return error?null:data;
        },
        catalog:async(auth,id)=>{
          const {data,error}=await createUserClient(auth).rpc('get_entity_email_templates',{p_entity_type:'unit',p_entity_id:id});return error?null:data;
        },
        sourceTemplates:async(auth,id)=>{
          const {data,error}=await createUserClient(auth).rpc('get_entity_email_templates',{p_entity_type:'occasion',p_entity_id:id});return error?null:data;
        },
        paymentInfo:async(auth,id,revision)=>{
          const {data,error}=await createUserClient(auth).rpc('get_occasion_setup_email_preview',{p_id:id,p_expected_revision:revision});
          return error?null:data?.paymentInfo??null;
        },
      },corsHeaders);
    }

    if (reqData.action === "authoringPreview") {
      if (req.method !== "POST") return Response.json({error:"Method not allowed"}, {status:405,headers:corsHeaders});
      return await authoringPreviewResponse(reqData, req.headers.get("Authorization") || "", {
        senderAddress: _DEFAULT_EMAIL || "",
        read: async (authorization, input) => {
          const {data,error} = await createUserClient(authorization).rpc('get_email_template_preview_context', {
            p_entity_type:input.entityType, p_entity_id:input.entityId,
            p_organization:input.organizationId, p_unit:input.unitId, p_code:input.code,
          });
          return error ? null : data;
        },
      }, corsHeaders);
    }

    if (reqData.action === "authoringContext") {
      if (req.method !== "POST") {
        return Response.json({ error: "Method not allowed" }, {
          status: 405,
          headers: corsHeaders,
        });
      }
      return await authoringContextResponse(
        reqData,
        req.headers.get("Authorization") || "",
        {
          senderAddress: _DEFAULT_EMAIL || "",
          catalog: async (authorization, entityType, entityId) => {
            const { data, error } = await createUserClient(authorization).rpc(
              "get_entity_email_templates",
              { p_entity_type: entityType, p_entity_id: entityId },
            );
            return error ? null : data;
          },
          resolve: getEmailTemplateAndWrapper,
          paymentAccounts: (context) => loadAuthoringPaymentAccounts(supabaseAdmin, context),
        },
        corsHeaders,
      );
    }

    return Response.json({ error: "Unsupported preview action" }, { status: 400, headers: corsHeaders });
  } catch (error) {
    console.error("Unexpected error:", error);
    return new Response(
      JSON.stringify({ error: "Unexpected error occurred" }),
      {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
        status: 500,
      },
    );
  }
});
