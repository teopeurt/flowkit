#[path = "../../flowkit-runtime/tests/shared/sql_contract.rs"]
mod sql_contract;

use postgres::{Client, NoTls};
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};

fn drop_and_verify(url: &str, schema: &str, store: &flowkit_postgres::PostgresStore) {
    store.drop_schema().expect("drop only this test schema");
    let mut client = Client::connect(url, NoTls).expect("reconnect to verify cleanup");
    let exists: bool = client
        .query_one(
            "SELECT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = $1)",
            &[&schema],
        )
        .expect("read schema cleanup state")
        .get(0);
    assert!(!exists, "shared contract schema was not removed");
}

#[test]
fn postgres_shared_contract() {
    let url =
        std::env::var("FLOWKIT_TEST_POSTGRES_URL").expect("disposable test database required");
    let suffix = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let schema = format!("flowkit_shared_{}_{}", std::process::id(), suffix);
    let store = flowkit_postgres::PostgresStore::connect(url.clone(), schema.clone())
        .expect("connect to isolated schema");
    let result = catch_unwind(AssertUnwindSafe(|| {
        sql_contract::run(|| store.clone());
    }));
    drop_and_verify(&url, &schema, &store);
    if let Err(panic) = result {
        resume_unwind(panic);
    }
}
