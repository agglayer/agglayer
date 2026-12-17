use super::DBError;
use crate::schema::{Codec as _, ColumnSchema};

/// The status of the iterator.
enum IteratorStatus {
    /// The iterator is initialized and ready to be used.
    Initialized,
    /// The iterator is currently progressing.
    Progressing,
    /// The iterator has reached the end.
    Done,
}

/// An iterator over the keys of a column.
pub struct KeysIterator<'a, C: ColumnSchema> {
    iter: rocksdb::DBRawIterator<'a>,
    status: IteratorStatus,
    direction: rocksdb::Direction,
    _phantom: std::marker::PhantomData<C>,
}

// Related issue: https://github.com/rust-lang/rust-clippy/issues/12908
#[allow(clippy::needless_lifetimes)]
impl<'a, C: ColumnSchema> KeysIterator<'a, C> {
    /// Creates a new iterator over the keys of a column using the given raw
    /// iterator and a direction.
    pub(crate) fn new(iter: rocksdb::DBRawIterator<'a>, direction: rocksdb::Direction) -> Self {
        Self {
            iter,
            direction,
            status: IteratorStatus::Initialized,
            _phantom: std::marker::PhantomData,
        }
    }
}

impl<C: ColumnSchema> Iterator for KeysIterator<'_, C> {
    type Item = Result<C::Key, DBError>;

    fn next(&mut self) -> Option<Self::Item> {
        match self.status {
            IteratorStatus::Done => {
                return None;
            }
            IteratorStatus::Initialized => {
                self.status = IteratorStatus::Progressing;
            }

            IteratorStatus::Progressing => match self.direction {
                rocksdb::Direction::Forward => self.iter.next(),
                rocksdb::Direction::Reverse => self.iter.prev(),
            },
        }

        // An invalid iterator can mean exhaustion or a RocksDB error.
        // Yield the error once so callers can detect an incomplete scan.
        if !self.iter.valid() {
            self.status = IteratorStatus::Done;

            return match self.iter.status() {
                Ok(()) => None,
                Err(error) => Some(Err(error.into())),
            };
        }

        self.iter
            .key()
            .map(|v| C::Key::decode(v).map_err(Into::into))
    }
}

pub struct ColumnIterator<'a, C: ColumnSchema> {
    iter: rocksdb::DBRawIterator<'a>,
    status: IteratorStatus,
    direction: rocksdb::Direction,
    _phantom: std::marker::PhantomData<C>,
}

type KeyValueResult<K, V> = Result<Option<(K, V)>, DBError>;

impl<'a, C: ColumnSchema> ColumnIterator<'a, C> {
    pub(crate) fn new(iter: rocksdb::DBRawIterator<'a>, direction: rocksdb::Direction) -> Self {
        Self {
            iter,
            direction,
            status: IteratorStatus::Initialized,
            _phantom: std::marker::PhantomData,
        }
    }

    fn parse_key_value(&self) -> KeyValueResult<C::Key, C::Value> {
        let key = self.iter.key().map(C::Key::decode).transpose()?;
        let value = self.iter.value().map(C::Value::decode).transpose()?;

        Ok(key.zip(value))
    }
}

impl<C: ColumnSchema> Iterator for ColumnIterator<'_, C> {
    type Item = Result<(C::Key, C::Value), DBError>;

    fn next(&mut self) -> Option<Self::Item> {
        match self.status {
            IteratorStatus::Done => {
                return None;
            }
            IteratorStatus::Initialized => {
                self.status = IteratorStatus::Progressing;
            }

            IteratorStatus::Progressing => match self.direction {
                rocksdb::Direction::Forward => self.iter.next(),
                rocksdb::Direction::Reverse => self.iter.prev(),
            },
        }

        // An invalid iterator is either exhausted (Ok status) or hit a
        // RocksDB error; surface the error once instead of truncating the
        // scan silently, since callers seed startup state from these scans.
        if !self.iter.valid() {
            self.status = IteratorStatus::Done;

            return match self.iter.status() {
                Ok(()) => None,
                Err(error) => Some(Err(error.into())),
            };
        }

        self.parse_key_value().transpose()
    }
}
