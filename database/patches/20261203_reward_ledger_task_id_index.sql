create index if not exists reward_ledger_task_id_idx
on public.reward_ledger(task_id)
where task_id is not null;