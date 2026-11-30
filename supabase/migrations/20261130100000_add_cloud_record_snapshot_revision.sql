-- Track a monotonically increasing revision for each workspace/entity cloud-record
-- collection. Clients compare the revision before and after keyset pagination so a
-- same-count update/delete/insert cannot silently produce a mixed pull snapshot.
create table if not exists public.cloud_record_workspace_revisions (
  workspace_id uuid not null,
  entity_type text not null,
  revision bigint not null default 0 check (revision >= 0),
  updated_at timestamptz not null default pg_catalog.clock_timestamp(),
  constraint cloud_record_workspace_revisions_pkey
    primary key (workspace_id, entity_type),
  constraint cloud_record_workspace_revisions_entity_nonempty
    check (nullif(pg_catalog.btrim(entity_type), '') is not null)
);

alter table public.cloud_record_workspace_revisions enable row level security;
revoke all on table public.cloud_record_workspace_revisions from public, anon, authenticated;

create or replace function private.bump_cloud_record_workspace_revision()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
begin
  if tg_op = 'DELETE' then
    insert into public.cloud_record_workspace_revisions as current_revision (
      workspace_id, entity_type, revision, updated_at
    )
    values (
      old.workspace_id, old.entity_type, 1, pg_catalog.clock_timestamp()
    )
    on conflict (workspace_id, entity_type)
    do update set
      revision = current_revision.revision + 1,
      updated_at = pg_catalog.clock_timestamp();
    return old;
  end if;

  insert into public.cloud_record_workspace_revisions as current_revision (
    workspace_id, entity_type, revision, updated_at
  )
  values (
    new.workspace_id, new.entity_type, 1, pg_catalog.clock_timestamp()
  )
  on conflict (workspace_id, entity_type)
  do update set
    revision = current_revision.revision + 1,
    updated_at = pg_catalog.clock_timestamp();

  if tg_op = 'UPDATE'
     and (old.workspace_id is distinct from new.workspace_id
       or old.entity_type is distinct from new.entity_type) then
    insert into public.cloud_record_workspace_revisions as current_revision (
      workspace_id, entity_type, revision, updated_at
    )
    values (
      old.workspace_id, old.entity_type, 1, pg_catalog.clock_timestamp()
    )
    on conflict (workspace_id, entity_type)
    do update set
      revision = current_revision.revision + 1,
      updated_at = pg_catalog.clock_timestamp();
  end if;

  return new;
end;
$function$;

revoke all on function private.bump_cloud_record_workspace_revision() from public, anon, authenticated;

drop trigger if exists cloud_records_workspace_revision_after_change on public.cloud_records;
create trigger cloud_records_workspace_revision_after_change
after insert or update or delete on public.cloud_records
for each row execute function private.bump_cloud_record_workspace_revision();

create or replace function public.get_cloud_record_revision(
  p_workspace_id uuid,
  p_entity_type text
)
returns bigint
language plpgsql
stable
security definer
set search_path = ''
as $function$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required to inspect cloud record revisions.'
      using errcode = '28000';
  end if;

  if p_workspace_id is null
     or nullif(pg_catalog.btrim(p_entity_type), '') is null then
    raise exception 'workspace and entity type are required.'
      using errcode = '22023';
  end if;

  if not private.is_workspace_member(p_workspace_id) then
    raise exception 'Workspace membership is required to inspect cloud record revisions.'
      using errcode = '42501';
  end if;

  return coalesce((
    select revision.revision
    from public.cloud_record_workspace_revisions as revision
    where revision.workspace_id = p_workspace_id
      and revision.entity_type = p_entity_type
  ), 0);
end;
$function$;

revoke all on function public.get_cloud_record_revision(uuid, text) from public, anon;
grant execute on function public.get_cloud_record_revision(uuid, text) to authenticated;
