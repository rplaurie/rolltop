//! In-memory full-text index over note titles and bodies, and folder titles.
//!
//! Text is split into words at every character that isn't a letter or digit, then
//! lowercased. A query matches a record when every query word is a prefix of some
//! word in the record's title or body.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Bound;

use uuid::Uuid;

#[derive(Default)]
pub(crate) struct SearchIndex {
    /// Word → records containing it.
    postings: BTreeMap<String, HashSet<Uuid>>,
    /// Record → its words, so a record can be removed or replaced.
    docs: HashMap<Uuid, Doc>,
}

struct Doc {
    title_words: HashSet<String>,
    words: HashSet<String>,
}

pub(crate) fn words(text: &str) -> impl Iterator<Item = String> + '_ {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
}

impl SearchIndex {
    /// Adds a record, replacing any earlier text for the same id.
    pub(crate) fn insert(&mut self, id: Uuid, title: &str, body: &str) {
        self.remove(id);
        let title_words: HashSet<String> = words(title).collect();
        let mut all = title_words.clone();
        all.extend(words(body));
        for word in &all {
            self.postings.entry(word.clone()).or_default().insert(id);
        }
        self.docs.insert(
            id,
            Doc {
                title_words,
                words: all,
            },
        );
    }

    pub(crate) fn remove(&mut self, id: Uuid) {
        let Some(doc) = self.docs.remove(&id) else {
            return;
        };
        for word in doc.words {
            if let Some(ids) = self.postings.get_mut(&word) {
                ids.remove(&id);
                if ids.is_empty() {
                    self.postings.remove(&word);
                }
            }
        }
    }

    /// Returns matching record ids with a score: how many query words match the
    /// title. Unordered. An empty query matches nothing.
    pub(crate) fn search(&self, query: &str) -> Vec<(Uuid, usize)> {
        let terms: Vec<String> = words(query).collect();
        let mut matches: Option<HashSet<Uuid>> = None;
        for term in &terms {
            let mut ids = HashSet::new();
            for (_, posting) in self
                .postings
                .range::<str, _>((Bound::Included(term.as_str()), Bound::Unbounded))
                .take_while(|(word, _)| word.starts_with(term.as_str()))
            {
                ids.extend(posting.iter().copied());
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
        assert!(index.postings.is_empty());
    }
}
