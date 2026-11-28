#include "ext/extensions.hpp"
#include "janet/helpers.hpp"

#include <algorithm>
#include <cctype>
#include <regex>
#include <sstream>
#include <string>
#include <vector>

namespace lr {

namespace {

struct FuzzyMatch {
    int score = 0;
    std::vector<int> indices;
    bool matched = false;
};

bool is_sep(char c) {
    return c == '/' || c == '\\' || c == '-' || c == '_' || c == '.' || c == ' ' || c == ':';
}

std::string ascii_lower(std::string_view sv) {
    std::string out(sv);
    for (char &c : out) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return out;
}

FuzzyMatch score_fuzzy(const std::string &query, const std::string &cand) {
    FuzzyMatch res;
    if (query.empty()) {
        res.matched = true;
        res.score = 0;
        return res;
    }
    if (cand.empty() || query.size() > cand.size()) {
        return res;
    }

    bool has_upper = std::any_of(query.begin(), query.end(), [](unsigned char c) {
        return std::isupper(c) != 0;
    });

    size_t qi = 0;
    size_t prev_match = std::string::npos;
    int score = 0;
    res.indices.reserve(query.size());

    for (size_t ci = 0; ci < cand.size() && qi < query.size(); ++ci) {
        char qc = query[qi];
        char cc = cand[ci];
        bool eq = has_upper ? (qc == cc)
                            : (std::tolower(static_cast<unsigned char>(qc)) ==
                               std::tolower(static_cast<unsigned char>(cc)));
        if (eq) {
            res.indices.push_back(static_cast<int>(ci));
            score += 10;
            if (ci == 0) {
                score += 18;
            } else {
                char prev = cand[ci - 1];
                if (is_sep(prev)) score += 14;
                else if (std::islower(static_cast<unsigned char>(prev)) &&
                         std::isupper(static_cast<unsigned char>(cc))) {
                    score += 12;
                }
            }
            if (prev_match != std::string::npos) {
                if (ci == prev_match + 1) score += 16;
                else score -= static_cast<int>(ci - prev_match - 1);
            }
            if (qc == cc) score += 2;
            prev_match = ci;
            ++qi;
        }
    }

    if (qi == query.size()) {
        score -= static_cast<int>(cand.size() - query.size()) / 4;
        res.matched = true;
        res.score = score;
    } else {
        res.indices.clear();
    }
    return res;
}

std::string extract_candidate_text(Janet item, const std::string &key_field) {
    if (janet_checktype(item, JANET_STRING) || janet_checktype(item, JANET_SYMBOL) ||
        janet_checktype(item, JANET_KEYWORD)) {
        return jhelp::to_std_string(item);
    }
    if (janet_checktype(item, JANET_TABLE) || janet_checktype(item, JANET_STRUCT)) {
        if (!key_field.empty()) {
            if (auto s = jhelp::opt_string_field(item, key_field.c_str())) return *s;
        }
        if (auto s = jhelp::opt_string_field(item, "title")) return *s;
        if (auto s = jhelp::opt_string_field(item, "name")) return *s;
        if (auto s = jhelp::opt_string_field(item, "text")) return *s;
    }
    return {};
}

std::string extract_orderless_haystack(Janet item, const std::string &key_field) {
    if (janet_checktype(item, JANET_STRING) || janet_checktype(item, JANET_SYMBOL) ||
        janet_checktype(item, JANET_KEYWORD)) {
        return jhelp::to_std_string(item);
    }
    if (janet_checktype(item, JANET_TABLE) || janet_checktype(item, JANET_STRUCT)) {
        std::string out;
        auto add = [&](const char *k) {
            if (auto s = jhelp::opt_string_field(item, k); s && !s->empty()) {
                if (!out.empty()) out.push_back(' ');
                out += *s;
            }
        };
        if (!key_field.empty()) add(key_field.c_str());
        add("title");
        add("name");
        add("sub");
        add("desc");
        add("author");
        add("series");
        add("tags");
        add("group");
        add("marginalia");
        return out;
    }
    return {};
}

extern "C" Janet cfun_fuzzy_filter(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    JanetByteView qv = janet_getbytes(argv, 0);
    Janet items_val = argv[1];
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        std::string query(reinterpret_cast<const char *>(qv.bytes), static_cast<size_t>(qv.len));
        const Janet *items = nullptr;
        int32_t len = 0;
        if (!janet_indexed_view(items_val, &items, &len)) {
            throw std::runtime_error("fuzzy/filter/apply expects an array or tuple of items");
        }
        std::string key_field;
        int limit = 200;
        if (!janet_checktype(opts, JANET_NIL)) {
            if (auto k = jhelp::opt_string_field(opts, "key")) key_field = *k;
            if (auto l = jhelp::opt_number_field(opts, "limit")) limit = std::max(1, static_cast<int>(*l));
        }

        struct Ranked {
            int32_t idx;
            int score;
            std::vector<int> indices;
        };
        std::vector<Ranked> ranked;
        ranked.reserve(static_cast<size_t>(len));

        for (int32_t i = 0; i < len; ++i) {
            std::string cand = extract_candidate_text(items[i], key_field);
            FuzzyMatch m = score_fuzzy(query, cand);
            if (m.matched) {
                ranked.push_back(Ranked{i, m.score, std::move(m.indices)});
            }
        }

        std::stable_sort(ranked.begin(), ranked.end(), [](const Ranked &a, const Ranked &b) {
            return a.score > b.score;
        });
        if (static_cast<int>(ranked.size()) > limit) {
            ranked.resize(static_cast<size_t>(limit));
        }

        JanetArray *out = janet_array(static_cast<int32_t>(ranked.size()));
        for (const auto &r : ranked) {
            JanetArray *idx_arr = janet_array(static_cast<int32_t>(r.indices.size()));
            for (int pos : r.indices) {
                janet_array_push(idx_arr, janet_wrap_number(static_cast<double>(pos)));
            }
            JanetTable *row = janet_table(3);
            janet_table_put(row, janet_ckeywordv("item"), items[r.idx]);
            janet_table_put(row, janet_ckeywordv("score"), janet_wrap_number(static_cast<double>(r.score)));
            janet_table_put(row, janet_ckeywordv("indices"), janet_wrap_array(idx_arr));
            janet_array_push(out, janet_wrap_table(row));
        }
        return janet_wrap_array(out);
    });
}

extern "C" Janet cfun_orderless_filter(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    JanetByteView qv = janet_getbytes(argv, 0);
    Janet items_val = argv[1];
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        std::string query(reinterpret_cast<const char *>(qv.bytes), static_cast<size_t>(qv.len));
        const Janet *items = nullptr;
        int32_t len = 0;
        if (!janet_indexed_view(items_val, &items, &len)) {
            throw std::runtime_error("orderless/filter/apply expects an array or tuple of items");
        }

        std::string key_field;
        int limit = 250;
        bool use_regex = false;
        if (!janet_checktype(opts, JANET_NIL)) {
            if (auto k = jhelp::opt_string_field(opts, "key")) key_field = *k;
            if (auto l = jhelp::opt_number_field(opts, "limit")) limit = std::max(1, static_cast<int>(*l));
            if (auto r = jhelp::opt_bool_field(opts, "regex")) use_regex = *r;
        }

        struct Token {
            bool negated = false;
            bool regex = false;
            std::string raw;
            std::string lower;
            std::regex rx;
            bool rx_ok = false;
        };
        std::vector<Token> tokens;
        std::istringstream iss(query);
        std::string tok;
        while (iss >> tok) {
            Token t;
            if (!tok.empty() && tok[0] == '!') {
                t.negated = true;
                tok.erase(tok.begin());
            }
            if (tok.empty()) continue;
            if (use_regex || (tok.size() > 1 && tok[0] == '~')) {
                t.regex = true;
                std::string pat = (tok[0] == '~') ? tok.substr(1) : tok;
                if (pat.empty()) continue;
                try {
                    t.rx = std::regex(pat, std::regex::ECMAScript | std::regex::icase | std::regex::optimize);
                    t.rx_ok = true;
                } catch (const std::regex_error &) {
                    t.rx_ok = false;
                }
            }
            t.raw = tok;
            t.lower = ascii_lower(tok);
            tokens.push_back(std::move(t));
        }

        struct Ranked {
            int32_t idx;
            int score;
        };
        std::vector<Ranked> ranked;
        ranked.reserve(static_cast<size_t>(len));

        for (int32_t i = 0; i < len; ++i) {
            std::string primary = extract_candidate_text(items[i], key_field);
            std::string hay = extract_orderless_haystack(items[i], key_field);
            std::string hay_lo = ascii_lower(hay);
            std::string prim_lo = ascii_lower(primary);

            if (tokens.empty()) {
                ranked.push_back(Ranked{i, 0});
                continue;
            }

            bool ok = true;
            int score = 0;
            for (const auto &t : tokens) {
                bool hit = false;
                if (t.regex) {
                    if (t.rx_ok) {
                        hit = std::regex_search(hay, t.rx);
                    }
                } else {
                    size_t pos_prim = prim_lo.find(t.lower);
                    if (pos_prim != std::string::npos) {
                        hit = true;
                        score += 30 - static_cast<int>(std::min<size_t>(pos_prim, 20));
                        if (pos_prim == 0) score += 20;
                    } else if (hay_lo.find(t.lower) != std::string::npos) {
                        hit = true;
                        score += 12;
                    }
                }
                if (t.negated ? hit : !hit) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                score -= static_cast<int>(primary.size()) / 6;
                ranked.push_back(Ranked{i, score});
            }
        }

        std::stable_sort(ranked.begin(), ranked.end(), [](const Ranked &a, const Ranked &b) {
            return a.score > b.score;
        });
        if (static_cast<int>(ranked.size()) > limit) {
            ranked.resize(static_cast<size_t>(limit));
        }

        JanetArray *out = janet_array(static_cast<int32_t>(ranked.size()));
        for (const auto &r : ranked) {
            JanetTable *row = janet_table(2);
            janet_table_put(row, janet_ckeywordv("item"), items[r.idx]);
            janet_table_put(row, janet_ckeywordv("score"), janet_wrap_number(static_cast<double>(r.score)));
            janet_array_push(out, janet_wrap_table(row));
        }
        return janet_wrap_array(out);
    });
}

const JanetReg fuzzy_cfuns[] = {
    {"filter/apply", cfun_fuzzy_filter, "(fuzzy/filter/apply query items &opt opts)\nScore and sort items by fuzzy match, returning [{:item :score :indices}]."},
    {nullptr, nullptr, nullptr},
};

const JanetReg orderless_cfuns[] = {
    {"filter/apply", cfun_orderless_filter, "(orderless/filter/apply query items &opt opts)\nSpace-separated out-of-order matcher with !negation and optional :regex."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_fuzzy_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "fuzzy", fuzzy_cfuns);
    janet_cfuns_prefix(env, "orderless", orderless_cfuns);
}

} // namespace lr
