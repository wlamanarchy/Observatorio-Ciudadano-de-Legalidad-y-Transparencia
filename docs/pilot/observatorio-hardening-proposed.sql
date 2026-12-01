-- BORRADOR DE MIGRACION: ejecutar solo tras recuperación, backup y prueba en entorno controlado.
-- Basado en las migraciones 001–006 del repositorio. No presupone que estén aplicadas.
begin;
create or replace function public.can_curate_scope(p_level text,p_region text,p_department text,p_municipality text)
returns boolean language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from public.profiles p where p.id=auth.uid() and p.active)
 and (public.has_global_role(array['admin_nacional','curador_nacional']) or exists(
 select 1 from public.territorial_roles r where r.user_id=auth.uid() and r.active
 and r.role in ('coordinador_regional','curador_territorial')
 and p_level<>'nacional'
 and (r.region is not null or r.department is not null or r.municipality is not null)
 and (r.region is null or r.region=p_region)
 and (r.department is null or r.department=p_department)
 and (r.municipality is null or r.municipality=p_municipality)));
$$;
revoke all on function public.can_curate_scope(text,text,text,text) from public,anon;
grant execute on function public.can_curate_scope(text,text,text,text) to authenticated;

-- Whitelist server-side; no copying contact, private notes or report metadata.
create or replace function public.sanitize_finding_payload()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
 select coalesce(jsonb_object_agg(key,value),'{}'::jsonb) into new.payload
 from jsonb_each(new.payload)
 where key=any(array['id','folio','nivel','region','departamento','municipio','territorio','ambitoTipo','ambitoNombre','entidadTipo','entidad','materia','impacto','rutaControl','actoTipo','actoId','fecha','clase','hecho','norma','fuente','verificacion','replica','publicado']);
 return new;
end;
$$;
revoke all on function public.sanitize_finding_payload() from public,anon,authenticated;
drop trigger if exists aa_sanitize_finding_payload on public.findings;
create trigger aa_sanitize_finding_payload before insert or update on public.findings
for each row execute function public.sanitize_finding_payload();

create or replace function public.resolve_report(p_report_id uuid,p_finding jsonb,p_outcome text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.reports%rowtype;
  v_finding_id uuid;
  v_entity_type text;
  v_route text;
begin
  select * into r from public.reports where id=p_report_id for update;
  if not found then raise exception 'Reporte no encontrado'; end if;
  if r.status not in ('received','triage','verification') then raise exception 'Reporte ya resuelto'; end if;
  if not public.can_curate_scope(r.level,r.region,r.department,r.municipality) then raise exception 'Sin competencia de curaduría para este territorio'; end if;
  if p_outcome='promoted' then
    if p_finding is null then raise exception 'Ficha requerida'; end if;
    if not public.can_curate_scope(coalesce(p_finding->>'nivel',r.level),coalesce(nullif(p_finding->>'region',''),r.region),coalesce(nullif(p_finding->>'departamento',''),r.department),coalesce(nullif(p_finding->>'municipio',''),r.municipality)) then raise exception 'Sin competencia para el ámbito de destino'; end if;
    select code into v_entity_type from public.control_entity_type_catalog where active=true and (code=p_finding->>'entidadTipo' or lower(name)=lower(p_finding->>'entidadTipo')) limit 1;
    select code into v_route from public.control_route_catalog where active=true and (code=p_finding->>'rutaControl' or lower(name)=lower(p_finding->>'rutaControl')) limit 1;
    v_finding_id:=gen_random_uuid();
    insert into public.findings(
      id,level,region,department,municipality,territory,scope_type_code,scope_name,entity_type_code,subject_matter,impact_level,control_route_code,
      entity_name,act_type,act_id,act_date,finding_class,verification_status,replica_status,published,payload,created_by,updated_by
    ) values (
      v_finding_id,coalesce(p_finding->>'nivel',r.level),coalesce(nullif(p_finding->>'region',''),r.region),coalesce(nullif(p_finding->>'departamento',''),r.department),
      coalesce(nullif(p_finding->>'municipio',''),r.municipality),coalesce(nullif(p_finding->>'territorio',''),r.territory),
      coalesce(nullif(p_finding->>'ambitoTipo',''),r.scope_type_code),coalesce(nullif(p_finding->>'ambitoNombre',''),r.scope_name),coalesce(v_entity_type,r.entity_type_code),
      coalesce(nullif(p_finding->>'materia',''),r.subject_matter),coalesce(nullif(p_finding->>'impacto',''),r.impact_level),coalesce(v_route,r.control_route_code),
      coalesce(p_finding->>'entidad',r.entity_name),coalesce(p_finding->>'actoTipo',r.act_type),coalesce(p_finding->>'actoId',r.act_id),coalesce(nullif(p_finding->>'fecha','')::date,r.act_date),
      coalesce(p_finding->>'clase',r.class_hint,'integridad'),coalesce(p_finding->>'verificacion','verificacion'),coalesce(p_finding->>'replica','no_notificado'),false,
      p_finding||jsonb_build_object('id',v_finding_id),auth.uid(),auth.uid()
    );
    update public.reports set status='promoted',resolved_at=now(),resolved_by=auth.uid() where id=p_report_id;
  elsif p_outcome='discarded' then
    update public.reports set status='discarded',resolved_at=now(),resolved_by=auth.uid() where id=p_report_id;
  else raise exception 'Resultado inválido'; end if;
end;
$$;
revoke all on function public.resolve_report(uuid,jsonb,text) from public,anon;
grant execute on function public.resolve_report(uuid,jsonb,text) to authenticated;


-- Block edits to verified public primary sources of published findings until explicit withdrawal.
create or replace function public.protect_published_primary_source()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if old.is_primary and old.verified and old.is_public and exists(
   select 1 from public.findings f where f.id=old.finding_id and f.published
 ) then
   raise exception 'Retire la ficha de publicación y documente la corrección antes de cambiar la fuente';
 end if;
 if tg_op='DELETE' then return old; end if;
 return new;
end;
$$;
revoke all on function public.protect_published_primary_source() from public,anon,authenticated;
drop trigger if exists protect_published_primary_source on public.sources;
create trigger protect_published_primary_source before update or delete on public.sources
for each row execute function public.protect_published_primary_source();

-- Do not silently trust an arbitrary flag: require a documented public primary source.
create or replace function public.enforce_finding_publication_quality()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if new.published then
   if new.verification_status<>'documentado' or new.replica_status not in ('respondido','no_aplica') then
     raise exception 'Publicación bloqueada: verificación y réplica pendientes';
   end if;
   if not exists(select 1 from public.sources s where s.finding_id=new.id and s.is_primary and s.is_public
      and s.verified and s.verified_by is not null and s.verified_at is not null
      and (nullif(btrim(s.url),'') is not null or nullif(btrim(s.reference),'') is not null)) then
      raise exception 'Publicación bloqueada: fuente pública primaria verificada y atribuible requerida';
   end if;
 end if;
 return new;
end;
$$;
revoke all on function public.enforce_finding_publication_quality() from public,anon,authenticated;
drop trigger if exists findings_publication_quality on public.findings;
create trigger findings_publication_quality before insert or update on public.findings
for each row execute function public.enforce_finding_publication_quality();
commit;
-- Pendientes antes de producción: revisar payloads históricos sin exponerlos, redactar texto libre,
-- documentar réplica real/expiración/motivación con transición transaccional y probar concurrencia.
