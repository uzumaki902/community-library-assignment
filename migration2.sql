-- ============================================================================
-- COMMUNITY LIBRARY — MIGRATION 002: RESERVATIONS
-- A member can reserve a book when every copy is out on loan, and is marked
-- as notified when a copy comes back.
-- Run after migration.sql (Part 1).
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 1. RESERVATIONS TABLE
--    status: open      = waiting in the queue
--            notified  = a copy came back and this member is next
--            fulfilled = the member borrowed the book
--            cancelled = the member gave up
-- ----------------------------------------------------------------------------

create table reservations (
  id           uuid primary key default gen_random_uuid(),
  member_id    uuid not null references members(id) on delete cascade,
  book_id      uuid not null references books(id)   on delete cascade,
  reserved_at  timestamptz not null default now(),
  status       text not null default 'open'
               check (status in ('open','notified','fulfilled','cancelled')),
  notified_at  timestamptz,
  closed_at    timestamptz
);


-- ----------------------------------------------------------------------------
-- 2. ONE ACTIVE RESERVATION PER MEMBER PER BOOK
--    Partial unique index: it only applies while the reservation is still
--    active, so a member can reserve the same book again after cancelling
--    or after borrowing it.
-- ----------------------------------------------------------------------------

create unique index uq_reservations_one_active
  on reservations (member_id, book_id)
  where status in ('open','notified');

create index idx_reservations_member on reservations (member_id);
create index idx_reservations_queue  on reservations (book_id, reserved_at)
  where status = 'open';


-- ----------------------------------------------------------------------------
-- 3. RULE: A BOOK CAN ONLY BE RESERVED WHEN EVERY COPY IS OUT ON LOAN
--    Compares copies currently on loan (returned_on is null) with
--    books.copies_total. SECURITY DEFINER is needed because loans is
--    protected by RLS, so a member cannot see other members' loans.
-- ----------------------------------------------------------------------------

create or replace function check_reservable()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_copies int;
  v_out    int;
begin
  select copies_total into v_copies from books where id = new.book_id;

  select count(*) into v_out
    from loans
   where book_id = new.book_id and returned_on is null;

  if v_out < v_copies then
    raise exception 'Copies of this book are still available, so it cannot be reserved'
      using errcode = 'check_violation';
  end if;

  if exists (
    select 1 from loans
     where book_id = new.book_id
       and member_id = new.member_id
       and returned_on is null
  ) then
    raise exception 'You already have this book on loan'
      using errcode = 'check_violation';
  end if;

  return new;
end;
$$;

create trigger trg_reservations_check
  before insert on reservations
  for each row execute function check_reservable();


-- ----------------------------------------------------------------------------
-- 4. NOTIFY WHEN A COPY COMES BACK
--    When a loan gets a returned_on date, the oldest open reservation for
--    that book becomes 'notified'. Sending the actual email or push is done
--    by an Edge Function or Database Webhook listening for this change.
-- ----------------------------------------------------------------------------

create or replace function notify_next_reservation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update reservations
     set status = 'notified', notified_at = now()
   where id = (
     select id from reservations
      where book_id = new.book_id and status = 'open'
      order by reserved_at
      limit 1
      for update skip locked
   );
  return new;
end;
$$;

create trigger trg_loans_returned
  after update of returned_on on loans
  for each row
  when (old.returned_on is null and new.returned_on is not null)
  execute function notify_next_reservation();


-- ----------------------------------------------------------------------------
-- 5. CLOSE THE RESERVATION WHEN THE MEMBER BORROWS THE BOOK
-- ----------------------------------------------------------------------------

create or replace function fulfil_reservation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update reservations
     set status = 'fulfilled', closed_at = now()
   where member_id = new.member_id
     and book_id   = new.book_id
     and status in ('open','notified');
  return new;
end;
$$;

create trigger trg_loans_borrowed
  after insert on loans
  for each row execute function fulfil_reservation();


-- ----------------------------------------------------------------------------
-- 6. ROW LEVEL SECURITY
--    Same approach as loans: private to the member. No anon access.
--    Members can read, create and cancel their own reservations only.
--    There is no delete policy, so reservations are cancelled, not erased.
-- ----------------------------------------------------------------------------

alter table reservations enable row level security;

create policy reservations_select_own on reservations
  for select
  using (auth.uid() = member_id);

create policy reservations_insert_own on reservations
  for insert
  with check (auth.uid() = member_id and status = 'open');

create policy reservations_cancel_own on reservations
  for update
  using (auth.uid() = member_id and status in ('open','notified'))
  with check (auth.uid() = member_id and status = 'cancelled');


-- ----------------------------------------------------------------------------
-- 7. VERIFICATION
--    Runs inside a sandbox block that is rolled back, so no test data stays.
--    "Em and the Big Hoom" has 1 copy, so one loan makes it fully out.
--    "The Guide" has 4 copies and only 1 out, so it must not be reservable.
-- ----------------------------------------------------------------------------

do $$
declare
  v_ok     boolean;
  v_asha   uuid;
  v_ravi   uuid;
  v_guide  uuid;
  v_em     uuid;
  v_status text;
begin
  select id into v_asha  from members where email = 'asha@example.com';
  select id into v_ravi  from members where email = 'ravi@example.com';
  select id into v_guide from books   where title = 'The Guide';
  select id into v_em    from books   where title = 'Em and the Big Hoom';

  v_ok := to_regclass('public.reservations') is not null;
  raise notice '[1/6] reservations table created ......... %', case when v_ok then 'PASS' else 'FAIL' end;

  select relrowsecurity into v_ok
    from pg_class where oid = 'public.reservations'::regclass;
  raise notice '[2/6] row level security enabled ......... %', case when v_ok then 'PASS' else 'FAIL' end;

  begin  -- sandbox: everything in here is rolled back at the end
    -- Setup: Ravi borrows the only copy of Em and the Big Hoom
    insert into loans (member_id, book_id) values (v_ravi, v_em);

    -- Copies still available (3 of 4 on the shelf) -> must be refused
    begin
      insert into reservations (member_id, book_id) values (v_asha, v_guide);
      v_ok := false;
    exception when check_violation then
      v_ok := true;
    end;
    raise notice '[3/6] book with copies free is refused ... %', case when v_ok then 'PASS' else 'FAIL' end;

    -- Every copy out -> reservation allowed
    begin
      insert into reservations (member_id, book_id) values (v_asha, v_em);
      v_ok := true;
    exception when others then
      v_ok := false;
    end;
    raise notice '[4/6] fully-out book can be reserved ..... %', case when v_ok then 'PASS' else 'FAIL' end;

    -- Same member, same book, still open -> must be refused
    begin
      insert into reservations (member_id, book_id) values (v_asha, v_em);
      v_ok := false;
    exception when unique_violation then
      v_ok := true;
    end;
    raise notice '[5/6] duplicate open reservation blocked . %', case when v_ok then 'PASS' else 'FAIL' end;

    -- Ravi returns the book -> Asha's reservation becomes 'notified'
    update loans set returned_on = current_date
     where book_id = v_em and returned_on is null;
    select status into v_status from reservations
     where member_id = v_asha and book_id = v_em;
    v_ok := v_status = 'notified';
    raise notice '[6/6] return notifies the reserver ....... %', case when v_ok then 'PASS' else 'FAIL' end;

    raise exception 'verification_rollback';
  exception when raise_exception then
    null;  -- expected: this undoes the test data
  end;
end$$;

-- END MIGRATION 002