//! In-memory full-text index over note titles and bodies, and folder titles.
//!
//! Text is split into words at every character that isn't a letter or digit, then
//! lowercased. A query matches a record when every query word is a prefix of some
//! word in the record's title or body.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::ops::Bound;
use std::sync::Arc;

use uuid::Uuid;

#[derive(Default)]
pub(crate) struct SearchIndex {
    /// Word → records containing it.
    postings: HashMap<Arc<str>, Posting>,
    /// The words of `postings`, for finding those that start with something. Looking up a word
    /// here takes much longer than there, so this is only for words that are new or gone.
    sorted: BTreeSet<Arc<str>>,
    /// Record → its words, so a record can be removed or replaced.
    docs: HashMap<Uuid, Doc>,
}

struct Posting {
    /// The same as the key, so that adding a record takes only one lookup.
    word: Arc<str>,
    ids: HashSet<Uuid>,
}

/// Both are sorted and have each word once.
struct Doc {
    title_words: Vec<Arc<str>>,
    /// Those of the title too.
    words: Vec<Arc<str>>,
}

/// The words of a record. Finding them is most of the work of [`SearchIndex::insert`], and
/// can be done on another thread.
pub(crate) struct Words {
    title: Vec<String>,
    /// Those of the title too.
    all: Vec<String>,
}

impl Words {
    pub(crate) fn of(title: &str, body: &str) -> Self {
        let unique = |words: &mut dyn Iterator<Item = String>| {
            let mut words: Vec<String> = words.collect();
            words.sort_unstable();
            words.dedup();
            words
        };
        Self {
            title: unique(&mut words(title)),
            all: unique(&mut words(title).chain(words(body))),
        }
    }
}

pub(crate) fn words(text: &str) -> impl Iterator<Item = String> + '_ {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
}

impl SearchIndex {
    /// Adds a record, replacing any earlier text for the same id.
    pub(crate) fn insert(&mut self, id: Uuid, title: &str, body: &str) {
        self.insert_words(id, Words::of(title, body));
    }

    /// Does the same with the words found before. Only words that are new to the record or
    /// gone from it change anything, so saving a long note again is quick.
    pub(crate) fn insert_words(&mut self, id: Uuid, words: Words) {
        let old = self.docs.remove(&id).map_or(Vec::new(), |doc| doc.words);
        let mut old = old.into_iter().peekable();
        let mut all = Vec::with_capacity(words.all.len());
        for word in words.all {
            while let Some(gone) = old.next_if(|o| **o < *word) {
                self.remove_posting(&gone, id);
            }
            if let Some(kept) = old.next_if(|o| **o == *word) {
                all.push(kept);
            } else {
                all.push(self.add_posting(word, id));
            }
        }
        for gone in old {
            self.remove_posting(&gone, id);
        }
        let title_words = (words.title.iter())
            .filter_map(|word| all.binary_search_by(|w| (**w).cmp(word)).ok())
            .map(|index| all[index].clone())
            .collect();
        self.docs.insert(
            id,
            Doc {
                title_words,
                words: all,
            },
        );
    }

    /// Returns the word as the index stores it.
    fn add_posting(&mut self, word: String, id: Uuid) -> Arc<str> {
        if let Some(posting) = self.postings.get_mut(word.as_str()) {
            posting.ids.insert(id);
            return posting.word.clone();
        }
        let word: Arc<str> = word.into();
        self.sorted.insert(word.clone());
        let posting = Posting {
            word: word.clone(),
            ids: HashSet::from([id]),
        };
        self.postings.insert(word.clone(), posting);
        word
    }

    fn remove_posting(&mut self, word: &str, id: Uuid) {
        if let Some(posting) = self.postings.get_mut(word) {
            posting.ids.remove(&id);
            if posting.ids.is_empty() {
                self.postings.remove(word);
                self.sorted.remove(word);
            }
        }
    }

    pub(crate) fn remove(&mut self, id: Uuid) {
        let Some(doc) = self.docs.remove(&id) else {
            return;
        };
        for word in doc.words {
            self.remove_posting(&word, id);
        }
    }

    /// Returns matching record ids with a score: how many query words match the
    /// title. Unordered. An empty query matches nothing.
    pub(crate) fn search(&self, query: &str) -> Vec<(Uuid, usize)> {
        let terms: Vec<String> = words(query).collect();
        let mut matches: Option<HashSet<Uuid>> = None;
        for term in &terms {
            let mut ids = HashSet::new();
            for word in self
                .sorted
                .range::<str, _>((Bound::Included(term.as_str()), Bound::Unbounded))
                .take_while(|word| word.starts_with(term.as_str()))
            {
                ids.extend(&self.postings[word].ids);
            }
            matches = Some(match matches {
                None => ids,
                Some(prev) => prev.intersection(&ids).copied().collect(),
            });
            if matches.as_ref().is_some_and(HashSet::is_empty) {
                break;
            }
        }
        matches
            .unwrap_or_default()
            .into_iter()
            .map(|id| {
                let title_words = &self.docs[&id].title_words;
                let score = terms
                    .iter()
                    .filter(|t| title_words.iter().any(|w| w.starts_with(t.as_str())))
                    .count();
                (id, score)
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ids(index: &SearchIndex, query: &str) -> HashSet<Uuid> {
        index.search(query).into_iter().map(|(id, _)| id).collect()
    }

    #[test]
    fn splits_and_lowercases() {
        let w: Vec<_> = words("Hello, **Wörld**! foo_bar 42").collect();
        assert_eq!(w, ["hello", "wörld", "foo", "bar", "42"]);
    }

    #[test]
    fn prefix_and_all_terms() {
        let mut index = SearchIndex::default();
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        index.insert(a, "Groceries", "milk, eggs and bread");
        index.insert(b, "Bread recipe", "flour water salt");
        assert_eq!(ids(&index, "bread"), HashSet::from([a, b]));
        assert_eq!(ids(&index, "BRE milk"), HashSet::from([a]));
        assert_eq!(ids(&index, "groc"), HashSet::from([a]));
        assert!(ids(&index, "milk flour").is_empty());
        assert!(ids(&index, "  ").is_empty());

        let scores: HashMap<_, _> = index.search("bread").into_iter().collect();
        assert_eq!(scores[&b], 1);
        assert_eq!(scores[&a], 0);
    }

    #[test]
    fn replace_and_remove() {
        let mut index = SearchIndex::default();
        let a = Uuid::new_v4();
        index.insert(a, "old", "text");
        index.insert(a, "new", "words");
        assert!(ids(&index, "old").is_empty());
        assert_eq!(ids(&index, "words"), HashSet::from([a]));
        index.remove(a);
        assert!(ids(&index, "new").is_empty());
        assert!(index.postings.is_empty() && index.sorted.is_empty());

        // Words that stay, move to the body, come and go.
        index.insert(a, "alpha beta", "gamma delta delta");
        index.insert(a, "beta", "alpha epsilon delta");
        for (word, score) in [("alpha", 0), ("beta", 1), ("delta", 0), ("epsilon", 0)] {
            assert_eq!(index.search(word), [(a, score)], "{word}");
        }
        assert!(ids(&index, "gamma").is_empty());
        assert_eq!((index.postings.len(), index.sorted.len()), (4, 4));
    }
}
