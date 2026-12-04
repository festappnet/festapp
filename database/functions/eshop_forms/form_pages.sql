CREATE TABLE IF NOT EXISTS public.form_pages (
    id uuid PRIMARY KEY,
    form bigint NOT NULL REFERENCES public.forms(id) ON DELETE CASCADE,
    "order" integer NOT NULL CHECK ("order" BETWEEN 0 AND 29),
    title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 160),
    description text CHECK (char_length(description) <= 1000),
    UNIQUE (form, id),
    UNIQUE (form, "order") DEFERRABLE INITIALLY DEFERRED
);

ALTER TABLE public.form_pages ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.form_pages FROM PUBLIC, anon, authenticated, service_role;
ALTER TABLE public.form_fields ADD COLUMN IF NOT EXISTS page_id uuid;
ALTER TABLE public.form_fields
    ADD CONSTRAINT form_fields_form_page_fk FOREIGN KEY (form, page_id)
    REFERENCES public.form_pages(form, id),
    ADD CONSTRAINT form_fields_page_is_root CHECK (page_id IS NULL OR NOT coalesce(is_ticket_field, false));
CREATE INDEX IF NOT EXISTS form_fields_page_idx ON public.form_fields(form, page_id) WHERE page_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.get_form_pages_internal(p_form bigint, p_fields jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'order',p."order",'title',p.title,
  'description',p.description) ORDER BY p."order"),'[]'::jsonb)
 FROM public.form_pages p WHERE p.form=p_form AND (p_fields IS NULL OR EXISTS(
  SELECT 1 FROM jsonb_array_elements(p_fields) f
  WHERE f->>'page_id'=p.id::text AND NOT coalesce((f->>'is_ticket_field')::boolean,false)));
$$;

-- The caller holds the parent form lock. Existing IDs stay in place during swaps.
CREATE OR REPLACE FUNCTION public.prepare_form_pages_internal(p_form bigint,p_input jsonb)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE pages jsonb:=p_input->'pages'; n integer; written integer;
BEGIN
 IF NOT p_input ? 'pages' AND NOT EXISTS(SELECT 1 FROM public.form_pages WHERE form=p_form) THEN
  RETURN;
 END IF;
 IF NOT coalesce(p_input->'client_capabilities' ? 'form_pages_v1',false)
    AND (p_input ?| ARRAY['pages','form_fields','deleted_field_ids']) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',426,'errorCode','FORM_PAGES_CLIENT_UPDATE_REQUIRED');
 END IF;
 IF pages IS NULL THEN RETURN; END IF;
 IF jsonb_typeof(pages)<>'array' THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGES');
 END IF;
 n:=jsonb_array_length(pages);
 IF n=1 OR n>30 OR EXISTS (
   SELECT 1 FROM jsonb_array_elements(pages) WITH ORDINALITY AS r(page,pos)
   WHERE jsonb_typeof(page) IS DISTINCT FROM 'object'
      OR coalesce(page->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      OR page->'order' IS DISTINCT FROM to_jsonb(pos-1)
      OR jsonb_typeof(page->'title') IS DISTINCT FROM 'string'
      OR char_length(btrim(page->>'title')) NOT BETWEEN 1 AND 160
      OR coalesce(jsonb_typeof(page->'description'),'null') NOT IN ('string','null')
      OR char_length(page->>'description')>1000
 ) OR n<>(SELECT count(DISTINCT lower(page->>'id')) FROM jsonb_array_elements(pages) page) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGES');
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(pages) page JOIN public.form_pages existing
     ON existing.id=(page->>'id')::uuid WHERE existing.form<>p_form) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGES');
 END IF;
 INSERT INTO public.form_pages(id,form,"order",title,description)
 SELECT (page->>'id')::uuid,p_form,(position-1)::integer,btrim(page->>'title'),page->>'description'
 FROM jsonb_array_elements(pages) WITH ORDINALITY AS r(page,position)
 ON CONFLICT(id) DO UPDATE SET "order"=excluded."order",title=excluded.title,description=excluded.description
 WHERE form_pages.form=p_form;
 GET DIAGNOSTICS written = ROW_COUNT;
 IF written<>n THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGES');
 END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.finish_form_pages_internal(p_form bigint,p_pages jsonb)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF p_pages='[]'::jsonb THEN
  UPDATE public.form_fields SET page_id=NULL WHERE form=p_form AND page_id IS NOT NULL;
 ELSIF (p_pages IS NOT NULL OR EXISTS(SELECT 1 FROM public.form_pages WHERE form=p_form))
    AND EXISTS(SELECT 1 FROM public.form_fields f WHERE f.form=p_form AND NOT coalesce(f.is_ticket_field,false)
      AND (f.page_id IS NULL OR (p_pages IS NOT NULL AND NOT EXISTS(
        SELECT 1 FROM jsonb_array_elements(p_pages) page WHERE (page->>'id')::uuid=f.page_id)))) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGE_MEMBERSHIP');
 END IF;
 IF p_pages IS NOT NULL THEN
  DELETE FROM public.form_pages p WHERE p.form=p_form AND NOT EXISTS(
    SELECT 1 FROM jsonb_array_elements(p_pages) page WHERE (page->>'id')::uuid=p.id);
 END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.copy_form_pages_internal(p_source bigint,p_target bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE mapping jsonb;
BEGIN
 PERFORM 1 FROM public.forms WHERE id=p_source FOR SHARE;
 WITH pages AS MATERIALIZED (
  SELECT id,gen_random_uuid() AS new_id,"order",title,description FROM public.form_pages WHERE form=p_source
 ), copied AS (
  INSERT INTO public.form_pages(id,form,"order",title,description)
  SELECT new_id,p_target,"order",title,description FROM pages RETURNING id
 )
 SELECT coalesce(jsonb_object_agg(p.id,p.new_id),'{}') INTO mapping FROM pages p JOIN copied c ON c.id=p.new_id;
 RETURN mapping;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_customer_form_revision_internal(p_form bigint,p_mode text)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT encode(extensions.digest((jsonb_build_array(p_form,CASE WHEN p_mode IN ('offer','waitlist') THEN p_mode ELSE 'sale' END,public.get_form_pages_internal(p_form),
   f.blueprint,coalesce((
    SELECT jsonb_agg(jsonb_build_array(ff.id,ff.page_id,ff."order",ff.type,ff.is_required,
     ff.is_hidden,ff.is_ticket_field,ff.product_type,ff.data,
     (SELECT jsonb_agg(product.id ORDER BY product."order",product.id)
      FROM eshop.products product WHERE product.product_type=ff.product_type AND NOT product.is_hidden)) ORDER BY ff."order",ff.id)
    FROM public.form_fields ff WHERE ff.form=p_form AND (NOT ff.is_hidden OR ff.type='ticket')
      AND (p_mode<>'waitlist' OR (ff.type NOT IN ('spot','product_type') AND ff.product_type IS NULL
        AND coalesce(ff.data->'product_dependent','false')<>'true'))
   ),'[]')) || CASE WHEN p_mode='waitlist' OR config.value IS NULL THEN '[]'::jsonb
    ELSE jsonb_build_array(config.value) END)::text,'sha256'),'hex')
 FROM public.forms f CROSS JOIN LATERAL (SELECT public.form_buyer_product_config_internal(f.id) value) config WHERE f.id=p_form;
$$;

CREATE OR REPLACE FUNCTION public.check_customer_form_revision_internal(p_form bigint,p_mode text,p_input jsonb)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE revision text:=p_input->>'form_revision';
BEGIN
 IF p_mode<>'waitlist' AND public.form_buyer_product_config_internal(p_form) IS NOT NULL THEN
  IF NOT coalesce(p_input->'client_capabilities' ? 'product_buyer_fields_v1',false) THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED')::text;
  ELSIF revision IS NULL THEN RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_DEFINITION_CHANGED')::text; END IF;
 END IF;
 IF revision IS NULL AND EXISTS(SELECT 1 FROM public.form_pages WHERE form=p_form) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode',
   CASE WHEN coalesce(p_input->'client_capabilities' ? 'form_pages_v1',false)
   THEN 'FORM_DEFINITION_CHANGED' ELSE 'FORM_PAGES_CLIENT_UPDATE_REQUIRED' END);
 END IF;
 IF revision IS NOT NULL AND revision IS DISTINCT FROM public.get_customer_form_revision_internal(p_form,p_mode) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_DEFINITION_CHANGED');
 END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.get_form_pages_internal(bigint,jsonb),
 public.prepare_form_pages_internal(bigint,jsonb),public.finish_form_pages_internal(bigint,jsonb),
 public.copy_form_pages_internal(bigint,bigint),public.get_customer_form_revision_internal(bigint,text),
 public.check_customer_form_revision_internal(bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
