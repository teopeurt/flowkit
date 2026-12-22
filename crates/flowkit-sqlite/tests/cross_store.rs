#[path = "../../flowkit-runtime/tests/shared/sql_contract.rs"]
mod sql_contract;

#[test]
fn sqlite_shared_contract() {
    let root = std::env::temp_dir().join(format!("flowkit-shared-{}", std::process::id()));
    std::fs::create_dir(&root).expect("create isolated database directory");
    let path = root.join("runs.sqlite");
    let result = std::panic::catch_unwind(|| {
        sql_contract::run(|| flowkit_sqlite::SqliteStore::open(&path).expect("open database"));
    });
    std::fs::remove_dir_all(root).expect("remove isolated database directory");
    if let Err(error) = result {
        std::panic::resume_unwind(error);
    }
}
