// SPDX-License-Identifier: MIT

use super::{Action, Family, Iface, Match};
use serde::Serialize;
use std::net::IpAddr;

/// `libnftables-json(5)`, RULESET.
#[derive(Serialize)]
pub struct Ruleset<'a> {
    nftables: Vec<Command<'a>>,
}

impl<'a> Ruleset<'a> {
    /// Delete `table` if it exists and recreate it with its chains and rules, in one batch `nft` applies atomically ([nft(8)](https://man7.org/linux/man-pages/man8/nft.8.html)).
    pub fn replace(table: &'a super::Table) -> Self {
        let chains = table.chains.iter().flat_map(|chain| {
            let rules = chain.rules.iter().map(|rule| {
                Command::Add(Object::Rule(Rule {
                    family: table.family.into(),
                    table: &table.name,
                    chain: &chain.name,
                    expr: rule
                        .matches
                        .iter()
                        .map(Statement::of_match)
                        .chain([Statement::of_action(rule.action)])
                        .collect(),
                }))
            });
            [Command::Add(Object::Chain(Chain {
                family: table.family.into(),
                table: &table.name,
                name: &chain.name,
                kind: chain.kind.into(),
                hook: chain.hook.into(),
                prio: chain.priority,
                policy: chain.policy.into(),
            }))]
            .into_iter()
            .chain(rules)
        });

        Self {
            nftables: Self::delete(table.family, &table.name)
                .nftables
                .into_iter()
                .chain([Command::Add(Object::Table(Table::of(
                    table.family,
                    &table.name,
                )))])
                .chain(chains)
                .collect(),
        }
    }

    /// Delete the table `name`; one that doesn't exist is not an error (it is added first, then deleted).
    pub fn delete(family: Family, name: &'a str) -> Self {
        Self {
            nftables: vec![
                Command::Add(Object::Table(Table::of(family, name))),
                Command::Delete(Object::Table(Table::of(family, name))),
            ],
        }
    }
}

/// `libnftables-json(5)`, COMMAND OBJECTS.
#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Command<'a> {
    Add(Object<'a>),
    Delete(Object<'a>),
}

/// `libnftables-json(5)`, RULESET ELEMENTS.
#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Object<'a> {
    Table(Table<'a>),
    Chain(Chain<'a>),
    Rule(Rule<'a>),
}

/// `libnftables-json(5)`, TABLE.
#[derive(Serialize)]
struct Table<'a> {
    family: &'static str,
    name: &'a str,
}

impl<'a> Table<'a> {
    fn of(family: Family, name: &'a str) -> Self {
        Self {
            family: family.into(),
            name,
        }
    }
}

/// `libnftables-json(5)`, CHAIN.
#[derive(Serialize)]
struct Chain<'a> {
    family: &'static str,
    table: &'a str,
    name: &'a str,
    #[serde(rename = "type")]
    kind: &'static str,
    hook: &'static str,
    prio: i32,
    policy: &'static str,
}

/// `libnftables-json(5)`, RULE.
#[derive(Serialize)]
struct Rule<'a> {
    family: &'static str,
    table: &'a str,
    chain: &'a str,
    expr: Vec<Statement>,
}

/// `libnftables-json(5)`, STATEMENTS.
#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Statement {
    Match(Comparison),
    Limit(Limit),
    #[serde(rename = "ct count")]
    CtCount(CtCount),
    Accept(()),
    Drop(()),
    Masquerade(()),
    Dnat(Dnat),
}

/// `libnftables-json(5)`, DNAT.
#[derive(Serialize)]
struct Dnat {
    family: &'static str,
    addr: IpAddr,
}

impl Statement {
    fn of_match(m: &Match) -> Self {
        let (op, left, right) = match m {
            Match::Ipv4Saddr(net) => ("==", Expr::payload("ip", "saddr"), Expr::v4(*net)),
            Match::Ipv4Daddr(net) => ("==", Expr::payload("ip", "daddr"), Expr::v4(*net)),
            Match::Ipv6Saddr(net) => ("==", Expr::payload("ip6", "saddr"), Expr::v6(*net)),
            Match::Ipv6Daddr(net) => ("==", Expr::payload("ip6", "daddr"), Expr::v6(*net)),
            Match::Iifname(iface) => ("==", Expr::Meta { key: "iifname" }, Expr::iface(iface)),
            Match::Oifname(iface) => ("==", Expr::Meta { key: "oifname" }, Expr::iface(iface)),
            Match::CtState(state) => (
                "in",
                Expr::Ct { key: "state" },
                Expr::Static((*state).into()),
            ),
            Match::Icmpv6Type(kind) => (
                "==",
                Expr::payload("icmpv6", "type"),
                Expr::Static((*kind).into()),
            ),
            Match::Skuid(uid) => (
                "==",
                Expr::Meta { key: "skuid" },
                Expr::Number(uid.as_raw()),
            ),
            Match::Dport(proto, ports) => (
                "==",
                Expr::payload((*proto).into(), "dport"),
                Expr::ports(ports),
            ),
            Match::RateOver { per_second, burst } => {
                return Self::Limit(Limit {
                    rate: *per_second,
                    per: "second",
                    burst: *burst,
                    inv: true,
                })
            }
            Match::CtCountOver(max) => {
                return Self::CtCount(CtCount {
                    val: *max,
                    inv: true,
                })
            }
            Match::Not(inner) => return Self::of_match(inner).negated(),
        };
        Self::Match(Comparison { op, left, right })
    }

    fn negated(self) -> Self {
        match self {
            Self::Match(comparison) => {
                let op = if comparison.op == "!=" { "==" } else { "!=" };
                Self::Match(Comparison { op, ..comparison })
            }
            Self::Limit(limit) => Self::Limit(Limit {
                inv: !limit.inv,
                ..limit
            }),
            Self::CtCount(count) => Self::CtCount(CtCount {
                inv: !count.inv,
                ..count
            }),
            Self::Accept(()) | Self::Drop(()) | Self::Masquerade(()) | Self::Dnat(_) => {
                unreachable!("a match never renders as an action")
            }
        }
    }

    fn of_action(action: Action) -> Self {
        match action {
            Action::Accept => Self::Accept(()),
            Action::Drop => Self::Drop(()),
            Action::Masquerade => Self::Masquerade(()),
            Action::Dnat(addr) => Self::Dnat(Dnat {
                family: Family::Ip.into(),
                addr: IpAddr::V4(addr),
            }),
        }
    }
}

/// `libnftables-json(5)`, LIMIT.
#[derive(Serialize)]
struct Limit {
    rate: u32,
    per: &'static str,
    burst: u32,
    inv: bool,
}

/// `libnftables-json(5)`, CT COUNT.
#[derive(Serialize)]
struct CtCount {
    val: u32,
    inv: bool,
}

/// `libnftables-json(5)`, MATCH.
#[derive(Serialize)]
struct Comparison {
    op: &'static str,
    left: Expr,
    right: Expr,
}

/// `libnftables-json(5)`, EXPRESSIONS.
#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Expr {
    Payload {
        protocol: &'static str,
        field: &'static str,
    },
    Meta {
        key: &'static str,
    },
    Ct {
        key: &'static str,
    },
    Prefix {
        addr: IpAddr,
        len: u8,
    },
    Range([u16; 2]),
    #[serde(untagged)]
    Static(&'static str),
    #[serde(untagged)]
    String(String),
    #[serde(untagged)]
    Number(u32),
}

impl Expr {
    fn payload(protocol: &'static str, field: &'static str) -> Self {
        Self::Payload { protocol, field }
    }

    fn v4(net: super::Ipv4Net) -> Self {
        Self::Prefix {
            addr: IpAddr::V4(net.network()),
            len: net.prefix.get(),
        }
    }

    fn v6(net: super::Ipv6Net) -> Self {
        Self::Prefix {
            addr: IpAddr::V6(net.network()),
            len: net.prefix.get(),
        }
    }

    /// A single port is a plain number, which is how nft lists one back.
    fn ports(ports: &std::ops::RangeInclusive<u16>) -> Self {
        let (first, last) = (*ports.start(), *ports.end());
        if first == last {
            return Self::Number(u32::from(first));
        }
        Self::Range([first, last])
    }

    /// nft reads a trailing `*` as a wildcard, so an exact name escapes its own.
    fn iface(iface: &Iface) -> Self {
        Self::String(match iface {
            Iface::Named(name) => match name.as_str().strip_suffix('*') {
                Some(stem) => format!("{stem}\\*"),
                None => name.as_str().to_owned(),
            },
            Iface::Prefixed(stem) => format!("{stem}*"),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::Statement;
    use crate::net::nft::{L4Proto, Match};
    use crate::net::IpNet;
    use pretty_assertions::assert_eq;
    use rstest::rstest;
    use serde_json::{json, Value};

    fn not(m: Match) -> Match {
        Match::Not(Box::new(m))
    }

    fn v4_daddr(net: &str) -> Match {
        let IpNet::V4(net) = net.parse().unwrap() else {
            unreachable!("{net} is IPv4")
        };
        Match::Ipv4Daddr(net)
    }

    fn tcp_dport(right: Value) -> Value {
        json!({"left": {"payload": {"protocol": "tcp", "field": "dport"}}, "right": right})
    }

    #[rstest]
    #[case::single_port(Match::Dport(L4Proto::Tcp, 25..=25), "==", tcp_dport(json!(25)))]
    #[case::port_range(Match::Dport(L4Proto::Tcp, 25..=26), "==", tcp_dport(json!({"range": [25, 26]})))]
    #[case::negated(not(Match::Dport(L4Proto::Tcp, 25..=25)), "!=", tcp_dport(json!(25)))]
    #[case::double_negation(not(not(Match::Dport(L4Proto::Tcp, 25..=25))), "==", tcp_dport(json!(25)))]
    #[case::negated_prefix(not(v4_daddr("10.0.0.0/8")), "!=", json!({
        "left": {"payload": {"protocol": "ip", "field": "daddr"}},
        "right": {"prefix": {"addr": "10.0.0.0", "len": 8}}}))]
    fn a_match_renders_its_operator_and_operands(
        #[case] m: Match,
        #[case] op: &str,
        #[case] mut operands: Value,
    ) {
        operands["op"] = json!(op);

        assert_eq!(
            serde_json::to_value(Statement::of_match(&m)).unwrap(),
            json!({"match": operands})
        );
    }

    #[rstest]
    #[case::rate_over(Match::RateOver { per_second: 5, burst: 9 },
        json!({"limit": {"rate": 5, "per": "second", "burst": 9, "inv": true}}))]
    #[case::rate_within(not(Match::RateOver { per_second: 5, burst: 9 }),
        json!({"limit": {"rate": 5, "per": "second", "burst": 9, "inv": false}}))]
    #[case::ct_count_over(Match::CtCountOver(7), json!({"ct count": {"val": 7, "inv": true}}))]
    #[case::ct_count_within(not(Match::CtCountOver(7)), json!({"ct count": {"val": 7, "inv": false}}))]
    fn a_threshold_renders_which_side_of_it_matches(#[case] m: Match, #[case] rendered: Value) {
        assert_eq!(
            serde_json::to_value(Statement::of_match(&m)).unwrap(),
            rendered
        );
    }
}
