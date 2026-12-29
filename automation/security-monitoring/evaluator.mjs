export function createEvaluator(db) {
  let after = { environment:"",organization:"0" };
  return async () => {
    const next = await db(`WITH p AS (SELECT $input j), scopes AS (
      SELECT DISTINCT e.environment,e.organization FROM security.events e,p
      WHERE e.evaluated_at IS NULL AND (e.environment,e.organization)>(j->>'environment',(j->>'organization')::bigint)
      ORDER BY e.environment,e.organization LIMIT 4
    ) SELECT coalesce(jsonb_agg(jsonb_build_object('environment',environment,'organization',organization::text)
      ORDER BY environment,organization),'[]') FROM scopes;`,after);
    after = next.length===4 ? next.at(-1) : { environment:"",organization:"0" };
    const results = await Promise.allSettled(next.map((scope) => db(
      "SELECT to_jsonb(security.evaluate(10,$input->>'environment',($input->>'organization')::bigint));",scope)));
    if (results.some((result) => result.status==="rejected")) throw new Error("scope_evaluation_failed");
  };
}
