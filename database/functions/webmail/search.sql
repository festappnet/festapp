CREATE OR REPLACE FUNCTION public.webmail_search_headers_internal(p_content jsonb)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=public,extensions AS $$
 SELECT public.f_unaccent(concat_ws(' ',p_content->>'subject',p_content->>'from',
  p_content->>'replyTo',p_content->>'to',p_content->>'cc',
  (SELECT string_agg(file->>'name',' ' ORDER BY ordinal)
   FROM jsonb_array_elements(p_content->'attachments') WITH ORDINALITY AS files(file,ordinal))));
$$;
REVOKE ALL ON FUNCTION public.webmail_search_headers_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_search_vector_internal(p_content jsonb)
RETURNS tsvector LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=public,extensions AS $$
 SELECT setweight(to_tsvector('simple',public.f_unaccent(left(coalesce(p_content->>'subject',''),2048))),'A')
  ||setweight(to_tsvector('simple',left(public.webmail_search_headers_internal(p_content-'subject'),16384)),'B')
  ||setweight(to_tsvector('simple',public.f_unaccent(left(coalesce(p_content->>'text',''),120000))),'D');
$$;
REVOKE ALL ON FUNCTION public.webmail_search_vector_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE INDEX IF NOT EXISTS webmail_message_search_headers_trgm ON mail.webmail_items
 USING gin (public.webmail_search_headers_internal(content) extensions.gin_trgm_ops)
 WHERE deleted_at IS NULL AND kind<>'draft' AND folder NOT IN ('trash','spam','drafts');
CREATE INDEX IF NOT EXISTS webmail_message_search_vector ON mail.webmail_items
 USING gin (public.webmail_search_vector_internal(content))
 WHERE deleted_at IS NULL AND kind<>'draft' AND folder NOT IN ('trash','spam','drafts');

CREATE INDEX IF NOT EXISTS webmail_search_own_drafts ON mail.webmail_items (author,mailbox,changed_at DESC,id)
 WHERE deleted_at IS NULL AND kind='draft' AND folder='drafts';

CREATE OR REPLACE FUNCTION public.webmail_search_mailboxes_internal(p_organization bigint,p_actor uuid,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE
 v_query text:=public.f_unaccent(btrim(p_data->>'query'));
 v_mailbox uuid:=(p_data->>'mailboxId')::uuid;
 v_limit integer:=coalesce((p_data->>'limit')::int,50);
 v_offset integer:=coalesce((p_data->>'offset')::int,0);
 v_after timestamptz:=(p_data->>'after')::timestamptz;
 v_before timestamptz:=(p_data->>'before')::timestamptz;
 v_pattern text;
 v_full tsquery;
 v_prefix tsquery:=''::tsquery;
BEGIN
 IF p_organization IS NULL OR v_query IS NULL OR length(v_query) NOT BETWEEN 1 AND 160
    OR v_limit NOT BETWEEN 1 AND 101 OR v_offset<0 THEN
  RAISE EXCEPTION 'webmail_invalid_request';
 END IF;
 v_pattern:='%'||replace(replace(replace(v_query,chr(92),chr(92)||chr(92)),'%',chr(92)||'%'),'_',chr(92)||'_')||'%';
 v_full:=websearch_to_tsquery('simple',v_query);
 -- Build prefixes only from plain alphanumeric tokens. Keep punctuation and quoted phrases literal in headers.
 IF v_query ~ '^[[:alnum:][:space:]]+$' THEN
  SELECT coalesce(to_tsquery('simple',string_agg(quote_literal(token[1])||CASE WHEN length(token[1])>1 THEN ':*' ELSE '' END,' & ' ORDER BY ordinal)),''::tsquery)
  INTO v_prefix FROM regexp_matches(v_query,'[[:alnum:]]+','g') WITH ORDINALITY AS terms(token,ordinal);
 END IF;
 RETURN (
  WITH accessible AS MATERIALIZED (
   SELECT b.id,s.history_cutoff FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
   JOIN mail.webmail_settings s ON s.organization=b.organization
   WHERE m.actor=p_actor AND b.organization=p_organization AND (v_mailbox IS NULL OR b.id=v_mailbox)
    AND public.can_read_webmail(b.id,p_actor)
  ), matches AS MATERIALIZED (
   -- Retain only keys and ranking data, never complete messages for all matches.
   SELECT x.changed_at,x.id,x.mailbox,
    (b.history_cutoff IS NULL OR x.changed_at>=b.history_cutoff) AS current_edition,
    CASE
     WHEN v_query IN (public.f_unaccent(x.content->>'subject'),public.f_unaccent(x.content->>'from')) THEN 3
     WHEN public.f_unaccent(x.content->>'subject') LIKE v_pattern THEN 2
     WHEN public.webmail_search_headers_internal(x.content) LIKE v_pattern THEN 1 ELSE 0
    END AS header_rank,
    greatest(ts_rank_cd(public.webmail_search_vector_internal(x.content),v_full),
     ts_rank_cd(public.webmail_search_vector_internal(x.content),v_prefix)) AS text_rank
   FROM accessible b JOIN mail.webmail_items x ON x.mailbox=b.id
   LEFT JOIN mail.webmail_flags f ON f.mailbox=x.mailbox AND f.item=x.id AND f.actor=p_actor
   WHERE x.deleted_at IS NULL
    AND ((x.kind<>'draft' AND x.folder NOT IN ('trash','spam','drafts'))
      OR (x.kind='draft' AND x.folder='drafts' AND x.author=p_actor))
    AND (public.webmail_search_headers_internal(x.content) LIKE v_pattern
      OR public.webmail_search_vector_internal(x.content) @@ v_full
      OR public.webmail_search_vector_internal(x.content) @@ v_prefix)
    AND (v_after IS NULL OR x.changed_at>=v_after) AND (v_before IS NULL OR x.changed_at<v_before)
    AND (p_data->'unread' IS DISTINCT FROM 'true'::jsonb
      OR NOT coalesce(f.seen,(x.content->>'initialRead')::boolean,x.kind<>'received'))
    AND (p_data->'hasAttachments' IS DISTINCT FROM 'true'::jsonb OR jsonb_array_length(x.content->'attachments')>0)
    AND (x.folder<>'outbox' OR (SELECT d.folder FROM public.webmail_delivery_internal(
     x.mailbox,x.id,x.revision,x.send_at,x.folder) d)='sent')
  ), page AS (
   SELECT * FROM matches x
   ORDER BY current_edition DESC,header_rank DESC,text_rank DESC,x.changed_at DESC,x.id,x.mailbox LIMIT v_limit OFFSET v_offset
  ), messages AS (
   SELECT coalesce(jsonb_agg(
    (public.webmail_item_internal(i,p_actor)-'html'-'bcc'-'delivery')
    ||jsonb_build_object('bcc','[]'::jsonb,'text',left(i.content->>'text',160))
    ORDER BY p.current_edition DESC,p.header_rank DESC,p.text_rank DESC,p.changed_at DESC,p.id,p.mailbox),'[]'::jsonb) AS items
   FROM page p JOIN mail.webmail_items i ON i.mailbox=p.mailbox AND i.id=p.id
  )
  SELECT CASE WHEN p_data->'includeTotal'='true'::jsonb THEN
   jsonb_build_object('rows',items,'total',(SELECT count(*) FROM matches)) ELSE items END FROM messages
 );
END $$;
REVOKE ALL ON FUNCTION public.webmail_search_mailboxes_internal(bigint,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
