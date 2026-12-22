//! Synchronous repository interface over tokio-postgres. The socket driver
//! has a dedicated runtime, so calls from Tauri and blocking workers share
//! the same implementation and never nest a Tokio runtime.
use chatos_desktop_postgres::{schema_name, DatabaseLease};
use futures_executor::block_on;
use std::{ops::Deref, path::Path, sync::OnceLock};
use tokio_postgres::{
    types::{ToSql, Type},
    Client, Config, NoTls,
};

#[derive(Debug)]
pub(crate) enum Error {
    QueryReturnedNoRows,
    InvalidQuery,
    Database(tokio_postgres::Error),
    Startup(std::io::Error),
}
pub(crate) type Result<T> = std::result::Result<T, Error>;

impl From<tokio_postgres::Error> for Error {
    fn from(e: tokio_postgres::Error) -> Self {
        #[cfg(test)]
        if let Some(db) = e.as_db_error() {
            eprintln!("PostgreSQL {}: {}", db.code().code(), db.message());
        }
        Self::Database(e)
    }
}
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Self::Startup(e)
    }
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Database(e) => e.fmt(f),
            Self::Startup(e) => e.fmt(f),
            Self::QueryReturnedNoRows => f.write_str("no rows found"),
            Self::InvalidQuery => f.write_str("invalid record"),
        }
    }
}
impl std::error::Error for Error {}

pub(crate) trait OptionalExtension<T> {
    fn optional(self) -> Result<Option<T>>;
}
impl<T> OptionalExtension<T> for Result<T> {
    fn optional(self) -> Result<Option<T>> {
        match self {
            Err(Error::QueryReturnedNoRows) => Ok(None),
            other => other.map(Some),
        }
    }
}

pub(crate) struct Parameter(Type, Box<dyn ToSql + Sync + Send>);
pub(crate) trait Bind {
    fn parameter(&self) -> Parameter;
    fn null() -> Parameter;
}
macro_rules! bind {
    ($ty:ty, $pg:ident, $encoded:ty, $convert:expr) => {
        impl Bind for $ty {
            fn parameter(&self) -> Parameter {
                Parameter(Type::$pg, Box::new(($convert)(self)))
            }
            fn null() -> Parameter {
                Parameter(Type::$pg, Box::new(None::<$encoded>))
            }
        }
    };
}
bind!(String, TEXT, String, String::clone);
bind!(str, TEXT, String, str::to_owned);
bind!(Vec<u8>, BYTEA, Vec<u8>, Vec::clone);
bind!([u8], BYTEA, Vec<u8>, <[u8]>::to_vec);
bind!(i64, INT8, i64, |v: &i64| *v);
bind!(i32, INT8, i64, |v: &i32| i64::from(*v));
bind!(u32, INT8, i64, |v: &u32| i64::from(*v));
bind!(bool, INT8, i64, |v: &bool| i64::from(*v));
impl<T: Bind + ?Sized> Bind for &T {
    fn parameter(&self) -> Parameter {
        (**self).parameter()
    }
    fn null() -> Parameter {
        T::null()
    }
}
impl<T: Bind> Bind for Option<T> {
    fn parameter(&self) -> Parameter {
        self.as_ref().map_or_else(T::null, Bind::parameter)
    }
    fn null() -> Parameter {
        T::null()
    }
}

macro_rules! params {
    ($($value:expr),* $(,)?) => {vec![$($crate::postgres::Bind::parameter(&$value)),*]};
}
pub(crate) use params;

pub(crate) trait Parameters {
    fn values(self) -> Vec<Parameter>;
}
impl Parameters for Vec<Parameter> {
    fn values(self) -> Vec<Parameter> {
        self
    }
}
impl Parameters for [(); 0] {
    fn values(self) -> Vec<Parameter> {
        Vec::new()
    }
}
macro_rules! array_params {
    ($($size:literal),*)=>{$(
        impl<T:Bind> Parameters for [T;$size] {
            fn values(self)->Vec<Parameter>{self.iter().map(Bind::parameter).collect()}
        }
    )*};
}
array_params!(1, 2, 3, 4, 5, 6);
pub(crate) fn params_from_iter<T: Bind>(values: Vec<T>) -> Vec<Parameter> {
    values.iter().map(Bind::parameter).collect()
}

pub(crate) struct Row<'a>(&'a tokio_postgres::Row);
pub(crate) trait Read: Sized {
    fn read(row: &tokio_postgres::Row, index: usize) -> Result<Self>;
}
macro_rules! decode {
    ($($ty:ty),*)=>{$(
        impl Read for $ty {
            fn read(row:&tokio_postgres::Row,index:usize)->Result<Self>{Ok(row.try_get(index)?)}
        }
    )*};
}
decode!(String, Option<String>, Vec<u8>, Option<Vec<u8>>, i32);
impl Read for Option<i64> {
    fn read(row: &tokio_postgres::Row, index: usize) -> Result<Self> {
        match *row.columns().get(index).ok_or(Error::InvalidQuery)?.type_() {
            Type::INT4 => Ok(row.try_get::<_, Option<i32>>(index)?.map(i64::from)),
            Type::BOOL => Ok(row.try_get::<_, Option<bool>>(index)?.map(i64::from)),
            _ => Ok(row.try_get(index)?),
        }
    }
}
impl Read for i64 {
    fn read(row: &tokio_postgres::Row, index: usize) -> Result<Self> {
        Option::<i64>::read(row, index)?.ok_or(Error::InvalidQuery)
    }
}
impl Read for bool {
    fn read(row: &tokio_postgres::Row, index: usize) -> Result<Self> {
        match i64::read(row, index)? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(Error::InvalidQuery),
        }
    }
}
impl Row<'_> {
    pub(crate) fn get<I: TryInto<usize>, T: Read>(&self, index: I) -> Result<T> {
        T::read(self.0, index.try_into().map_err(|_| Error::InvalidQuery)?)
    }
}

pub(crate) struct Connection {
    client: Client,
    _lease: DatabaseLease,
}
pub(crate) struct Transaction<'a> {
    db: &'a mut Connection,
    completed: bool,
}
impl Deref for Transaction<'_> {
    type Target = Connection;
    fn deref(&self) -> &Self::Target {
        self.db
    }
}
impl Transaction<'_> {
    pub(crate) fn commit(mut self) -> Result<()> {
        self.db.execute_batch("COMMIT")?;
        self.completed = true;
        Ok(())
    }
}
impl Drop for Transaction<'_> {
    fn drop(&mut self) {
        if !self.completed {
            let _ = self.db.execute_batch("ROLLBACK");
        }
    }
}

impl Connection {
    pub(crate) fn open(path: impl AsRef<Path>) -> Result<Self> {
        Self::connect(path.as_ref(), false)
    }
    pub(crate) fn read_only(path: impl AsRef<Path>) -> Result<Self> {
        Self::connect(path.as_ref(), true)
    }
    fn connect(path: &Path, read_only: bool) -> Result<Self> {
        static DRIVER: OnceLock<std::io::Result<tokio::runtime::Runtime>> = OnceLock::new();
        let driver = DRIVER
            .get_or_init(|| {
                tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()
            })
            .as_ref()
            .map_err(|e| std::io::Error::other(e.to_string()))?;
        let schema = schema_name(path)?;
        let lease = DatabaseLease::acquire()?;
        let url = url::Url::parse(&lease.url()?).map_err(|_| Error::InvalidQuery)?;
        let mut config = Config::new();
        config
            .user(url.username())
            .password(url.password().ok_or(Error::InvalidQuery)?)
            .dbname("postgres")
            .port(url.port().unwrap_or(5432))
            .host(
                url.query_pairs()
                    .find(|(k, _)| k == "host")
                    .map(|(_, v)| v.into_owned())
                    .as_deref()
                    .unwrap_or("127.0.0.1"),
            )
            .options(&format!(
                "-c search_path={schema} -c lock_timeout=30000 -c client_min_messages=warning"
            ));
        let client = block_on(driver.spawn(async move {
            let (client, io) = config.connect(NoTls).await?;
            tokio::spawn(async move {
                let _ = io.await;
            });
            Ok::<_, tokio_postgres::Error>(client)
        }))
        .map_err(std::io::Error::other)??;
        let db = Self {
            client,
            _lease: lease,
        };
        if read_only {
            db.execute_batch("SET default_transaction_read_only=on")?;
        } else {
            db.execute_batch(&format!("BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('{schema}',0)); CREATE SCHEMA IF NOT EXISTS {schema}; COMMIT"))?;
        }
        Ok(db)
    }
    pub(crate) fn transaction(&mut self) -> Result<Transaction<'_>> {
        self.execute_batch(
            "BEGIN; SELECT pg_advisory_xact_lock(hashtextextended(current_schema()::text,0))",
        )?;
        Ok(Transaction {
            db: self,
            completed: false,
        })
    }
    pub(crate) fn execute_batch(&self, sql: &str) -> Result<()> {
        Ok(block_on(self.client.batch_execute(sql))?)
    }
    pub(crate) fn install(&mut self, component: &str, ddl: &str) -> Result<()> {
        let tx = self.transaction()?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS desktop_components(component TEXT PRIMARY KEY,version BIGINT NOT NULL)")?;
        let current: Option<i64> = tx
            .query_row(
                "SELECT version FROM desktop_components WHERE component=$1",
                [component],
                |row| row.get(0),
            )
            .optional()?;
        match current {
            Some(1) => {}
            Some(_) => return Err(Error::InvalidQuery),
            None => {
                tx.execute_batch(ddl)?;
                tx.execute("INSERT INTO desktop_components VALUES($1,1)", [component])?;
            }
        }
        tx.commit()
    }
    pub(crate) fn prepare(&self, sql: &str) -> Result<Statement<'_>> {
        Ok(Statement {
            db: self,
            sql: sql.to_owned(),
        })
    }
    pub(crate) fn execute(&self, sql: &str, params: impl Parameters) -> Result<usize> {
        let values = params.values();
        let types = values.iter().map(|v| v.0.clone()).collect::<Vec<_>>();
        let args = values
            .iter()
            .map(|v| v.1.as_ref() as &(dyn ToSql + Sync))
            .collect::<Vec<_>>();
        let stmt = block_on(self.client.prepare_typed(sql, &types))?;
        Ok(block_on(self.client.execute(&stmt, &args))? as usize)
    }
    pub(crate) fn query_row<T>(
        &self,
        sql: &str,
        params: impl Parameters,
        map: impl FnOnce(&Row<'_>) -> Result<T>,
    ) -> Result<T> {
        let rows = self.rows(sql, params)?;
        map(&Row(rows.first().ok_or(Error::QueryReturnedNoRows)?))
    }
    fn rows(&self, sql: &str, params: impl Parameters) -> Result<Vec<tokio_postgres::Row>> {
        let values = params.values();
        let args = values
            .iter()
            .map(|v| (v.1.as_ref() as &(dyn ToSql + Sync), v.0.clone()))
            .collect::<Vec<_>>();
        Ok(block_on(self.client.query_typed(sql, &args))?)
    }
}
pub(crate) struct Statement<'a> {
    db: &'a Connection,
    sql: String,
}
impl Statement<'_> {
    pub(crate) fn query_map<T>(
        &mut self,
        params: impl Parameters,
        mut map: impl FnMut(&Row<'_>) -> Result<T>,
    ) -> Result<std::vec::IntoIter<Result<T>>> {
        Ok(self
            .db
            .rows(&self.sql, params)?
            .iter()
            .map(|r| map(&Row(r)))
            .collect::<Vec<_>>()
            .into_iter())
    }
    pub(crate) fn query_row<T>(
        &mut self,
        params: impl Parameters,
        map: impl FnOnce(&Row<'_>) -> Result<T>,
    ) -> Result<T> {
        self.db.query_row(&self.sql, params, map)
    }
}
