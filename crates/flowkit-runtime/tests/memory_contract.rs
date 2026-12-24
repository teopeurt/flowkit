#[path = "shared/sql_contract.rs"]
mod sql_contract;

use flowkit_runtime::MemoryStore;

#[test]
fn memory_store_runs_shared_contract_with_shared_clone_factory() {
    let shared = MemoryStore::default();
    sql_contract::run::<MemoryStore, _>(|| shared.clone());
}
