-- Historical import is isolated from live SMTP routing and all outgoing producers.
CREATE TABLE mail.webmail_workspace_imports (
 mailbox uuid NOT NULL, source_key text NOT NULL CHECK(length(source_key) BETWEEN 1 AND 512),
 source_thread text CHECK(length(source_thread) BETWEEN 1 AND 512), item uuid NOT NULL,
 source_digest text NOT NULL CHECK(source_digest ~ '^[0-9a-f]{64}$'),
 raw_sha256 text CHECK(raw_sha256 ~ '^[0-9a-f]{64}$'), raw_size bigint NOT NULL CHECK(raw_size>=0),
 imported_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(mailbox,source_key), UNIQUE(mailbox,item),
 FOREIGN KEY(mailbox,item) REFERENCES mail.webmail_items ON DELETE CASCADE
);
CREATE INDEX webmail_workspace_thread ON mail.webmail_workspace_imports(mailbox,source_thread)
 WHERE source_thread IS NOT NULL;
ALTER TABLE mail.webmail_workspace_imports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_workspace_imports FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_workspace_target(p_organization bigint,p_recipient text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (SELECT jsonb_build_object('mailboxId',a.mailbox,'organization',a.organization,'address',a.address,
   'mailboxQuotaBytes',s.mailbox_quota_bytes,'usedBytes',b.used_bytes)
  FROM mail.webmail_addresses a JOIN mail.webmail_boxes b ON a.mailbox=b.id
  JOIN mail.webmail_settings s ON s.organization=a.organization
  WHERE a.is_primary AND a.address=lower(btrim(p_recipient)) AND a.organization=p_organization);
END $$;

CREATE OR REPLACE FUNCTION public.webmail_workspace_receipts(p_organization bigint,p_recipient text,p_source_keys text[])
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid;
BEGIN
 PERFORM public.require_service_role();
 box:=(public.webmail_workspace_target(p_organization,p_recipient)->>'mailboxId')::uuid;
 IF box IS NULL OR coalesce(cardinality(p_source_keys),0)>500 THEN RAISE EXCEPTION 'webmail_invalid_receipt_request'; END IF;
 RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.item,'mailboxId',r.mailbox,'sourceKey',r.source_key,
   'digest',r.source_digest,'rawSize',r.raw_size,'rawSha256',r.raw_sha256,'purged',i.purged_at IS NOT NULL)
   ORDER BY r.source_key),'[]')
  FROM mail.webmail_workspace_imports r JOIN mail.webmail_items i ON (i.mailbox,i.id)=(r.mailbox,r.item)
  WHERE r.mailbox=box AND r.source_key=ANY(p_source_keys));
END $$;

CREATE OR REPLACE FUNCTION public.webmail_workspace_counts(p_organization bigint,p_recipient text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid;
BEGIN
 PERFORM public.require_service_role();
 box:=(public.webmail_workspace_target(p_organization,p_recipient)->>'mailboxId')::uuid;
 IF box IS NULL THEN RAISE EXCEPTION 'webmail_invalid_target'; END IF;
 RETURN (SELECT jsonb_build_object('mailboxId',box,'count',count(*),'rawBytes',coalesce(sum(r.raw_size),0),
   'purged',count(*) FILTER(WHERE i.purged_at IS NOT NULL))
  FROM mail.webmail_workspace_imports r JOIN mail.webmail_items i ON (i.mailbox,i.id)=(r.mailbox,r.item)
  WHERE r.mailbox=box);
END $$;

CREATE OR REPLACE FUNCTION public.webmail_import_workspace(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 org bigint:=(p_data->>'organization')::bigint; box uuid:=(p_data->>'mailboxId')::uuid;
 source_id text:=p_data->>'sourceKey'; source_conversation text:=nullif(p_data->>'sourceThread','');
 source_account_key text:=nullif(p_data->>'sourceAccount','');
 fingerprint text:=p_data->>'digest'; raw text:=p_data->>'rawKey'; raw_size_bytes bigint:=(p_data->>'rawSize')::bigint;
 archived_at timestamptz:=(p_data->>'date')::timestamptz; destination text:=p_data->>'folder';
 entry uuid:=gen_random_uuid(); parent uuid; parent_item uuid; header_thread uuid; existing mail.webmail_workspace_imports;
 files jsonb:=coalesce(p_data->'attachments','[]'); labels_in text[]; body jsonb; storage_bytes bigint;
 archive_provider text:=p_data->>'archiveProvider';
BEGIN
 PERFORM public.require_service_role();
 -- Lock in the same order used by configuration, mailbox writes and garbage collection.
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR SHARE;
 PERFORM 1 FROM mail.webmail_boxes WHERE id=box AND organization=org FOR UPDATE;
 IF NOT FOUND OR box IS DISTINCT FROM (public.webmail_workspace_target(org,p_data->>'recipient')->>'mailboxId')::uuid
 THEN RAISE EXCEPTION 'webmail_invalid_target'; END IF;
 IF coalesce(length(source_id),0) NOT BETWEEN 1 AND 512 OR length(source_conversation)>512
  OR (source_account_key IS NOT NULL AND source_account_key !~ '^[0-9a-f]{64}$')
  OR coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawSha256' !~ '^[0-9a-f]{64}$'
  OR coalesce(raw_size_bytes,-1) NOT BETWEEN 0 AND 268435456
  OR coalesce(raw,'') !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR archived_at IS NULL OR NOT isfinite(archived_at) OR coalesce(destination,'') NOT IN ('inbox','sent','archive','spam','trash','drafts')
  OR jsonb_typeof(files)<>'array' OR EXISTS(SELECT 1 FROM jsonb_array_elements(files) f
   WHERE (f->>'id')::uuid IS NULL OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 268435456)
 THEN RAISE EXCEPTION 'webmail_invalid_source'; END IF;
 IF archive_provider IS NOT NULL AND (
  archive_provider<>'lark' OR p_data->'archiveSpam' IS DISTINCT FROM 'false'::jsonb OR destination='spam'
  OR jsonb_typeof(p_data->'archiveSentCopy') IS DISTINCT FROM 'boolean'
  OR (destination='sent' AND p_data->'archiveSentCopy'<>'true'::jsonb)
  OR (destination='drafts' AND p_data->'archiveSentCopy'<>'false'::jsonb)
  OR jsonb_typeof(p_data->'archiveLabels') IS DISTINCT FROM 'array'
 ) THEN RAISE EXCEPTION 'webmail_invalid_source'; END IF;
 SELECT * INTO existing FROM mail.webmail_workspace_imports WHERE mailbox=box AND source_key=source_id;
 IF FOUND THEN
  IF existing.source_digest<>fingerprint OR existing.raw_size<>raw_size_bytes
    OR existing.raw_sha256 IS DISTINCT FROM p_data->>'rawSha256'
   THEN RAISE EXCEPTION 'webmail_source_conflict'; END IF;
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE raw_key=raw) THEN
   PERFORM public.webmail_detach_incoming_internal(raw,files);
  END IF;
  RETURN jsonb_build_object('id',existing.item,'mailboxId',box,'duplicate',true);
 END IF;
 IF EXISTS(SELECT 1 FROM mail.webmail_items WHERE raw_key=raw) THEN RAISE EXCEPTION 'webmail_object_in_use'; END IF;
 SELECT coalesce(jsonb_agg(value-'key'),'[]') INTO files FROM jsonb_array_elements(files);
 IF archive_provider='lark' THEN
  labels_in:=ARRAY(SELECT jsonb_array_elements_text(p_data->'archiveLabels'));
  IF cardinality(labels_in)>100 OR EXISTS(SELECT 1 FROM unnest(labels_in) label
    WHERE label IS NULL OR label NOT LIKE 'Lark/%' OR length(label)>120 OR label~'[[:cntrl:]]')
  THEN RAISE EXCEPTION 'webmail_invalid_source'; END IF;
 ELSE
  labels_in:=ARRAY(SELECT jsonb_array_elements_text(p_data->'gmailLabels'));
 END IF;
 body:=public.webmail_reference_data_internal(p_data)||jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc',coalesce(p_data->'bcc','[]'),
  'subject',coalesce(p_data->>'subject',''),'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),
  'attachments',files,'archivedSource',true,'sourceKey',source_id,'sourceThread',source_conversation,
  'initialRead',coalesce((p_data->>'read')::boolean,true),
  'initialStarred',coalesce((p_data->>'starred')::boolean,false));
 IF archive_provider='lark' THEN
  body:=body||jsonb_build_object('archiveProvider',archive_provider,'archivedSentCopy',p_data->'archiveSentCopy');
 ELSE
  body:=body||jsonb_build_object('gmailLabels',labels_in);
 END IF;
 storage_bytes:=raw_size_bytes+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(files)),0);
 IF NOT public.webmail_space_internal(box,storage_bytes+octet_length(body::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=raw) THEN
  PERFORM public.webmail_detach_incoming_internal(raw,files);
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 SELECT item,thread INTO parent_item,header_thread FROM public.webmail_header_parent_internal(box,p_data);
 IF source_conversation IS NOT NULL AND source_account_key IS NOT NULL THEN
  SELECT (array_agg(DISTINCT i.thread_id))[1] INTO parent
  FROM mail.webmail_workspace_imports r JOIN mail.webmail_items i ON (i.mailbox,i.id)=(r.mailbox,r.item)
  WHERE r.mailbox=box AND r.source_thread=source_conversation AND r.source_account=source_account_key
  HAVING count(DISTINCT i.thread_id)=1;
  IF parent IS DISTINCT FROM header_thread THEN parent_item:=NULL; END IF;
 ELSE
  parent:=header_thread;
 END IF;
 -- Use received storage semantics even for historical Sent/Drafts. An archive
 -- item can never satisfy webmail_submit_internal's live draft condition.
 -- Archived Trash is historical placement. Only a later local move starts
 -- retention; explicitly emptying Trash still sets deleted_at.
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,reply_to_id,kind,changed_at,folder,labels,raw_key,internet_id,from_name,content,incoming_bytes,spammed_at)
 VALUES(box,entry,coalesce(parent,entry),parent_item,'received',archived_at,destination,labels_in,raw,
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),
  nullif(btrim(left(p_data->>'fromName',160)),''),body,storage_bytes,CASE WHEN destination='spam' THEN now() END);
 INSERT INTO mail.webmail_workspace_imports(mailbox,source_key,source_thread,source_account,item,source_digest,raw_sha256,raw_size)
 VALUES(box,source_id,source_conversation,source_account_key,entry,fingerprint,p_data->>'rawSha256',raw_size_bytes);
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+storage_bytes+octet_length(body::text) WHERE id=box;
 RETURN jsonb_build_object('id',entry,'mailboxId',box,'duplicate',false);
END $$;
REVOKE ALL ON FUNCTION public.webmail_workspace_target(bigint,text),public.webmail_workspace_receipts(bigint,text,text[]),
 public.webmail_workspace_counts(bigint,text),public.webmail_import_workspace(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_workspace_target(bigint,text),public.webmail_workspace_receipts(bigint,text,text[]),
 public.webmail_workspace_counts(bigint,text),public.webmail_import_workspace(jsonb) TO service_role;
