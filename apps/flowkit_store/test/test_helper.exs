{:ok, _} = FlowkitStore.Repo.start_link([])
FlowkitStore.Repo.query!("SELECT 1")

# The bounded control pool (E17): configured in config/test.exs; starting it
# here routes renew/recover/cleanup/maintenance to the control pool while run/
# task/claim traffic stays on the data pool.
{:ok, _} = FlowkitStore.ControlRepo.start_link([])
FlowkitStore.ControlRepo.query!("SELECT 1")

ExUnit.start()
