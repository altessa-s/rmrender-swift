// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import RMLines
import Synchronization

/// The evaluator for template expressions.
///
/// The files hold more than arithmetic:
/// `"templateWidth < mobileMaxWidth || templateHeight < mobileMaxWidth
///   ? mobileOffsetY : magicOffsetY"`.
/// Hence a parser with precedence rather than substituting numbers. Boolean
/// values are 1 and 0, as in the original format.
struct TemplateExpression: Sendable {
    /// The expression's tokens, in order.
    private let tokens: [Token]

    /// One token of an expression.
    private enum Token: Equatable {
        /// A numeric literal.
        case number(Double)
        /// A name to be looked up in the environment.
        case identifier(String)
        /// An operator or a bracket.
        case symbol(String)
    }

    /// Creates an expression from `source`, or throws where it does not tokenize.
    public init(_ source: String) throws {
        tokens = try Self.tokenize(source)
    }

    /// The expression of a source string, tokenized once.
    ///
    /// A template's expressions are the same handful of strings evaluated
    /// once per cell of a grid, so without this the tokenizer would run
    /// thousands of times over the same few characters. The store is bounded and dropped whole when
    /// it fills: the set of strings in the templates is small, and a page
    /// that somehow brings its own is not worth growing memory for.
    static func compiled(_ source: String) throws -> TemplateExpression {
        if let cached = store.withLock({ $0[source] }) { return cached }

        let expression = try TemplateExpression(source)
        store.withLock { compiled in

            if compiled.count >= storeCeiling { compiled.removeAll(keepingCapacity: true) }

            compiled[source] = expression
        }
        return expression
    }

    /// The expressions tokenized so far, by source.
    private static let store = Mutex<[String: TemplateExpression]>([:])
    /// The number of expressions after which the store is emptied.
    private static let storeCeiling = 512

    /// The value of the expression in a given environment.
    public func value(in environment: [String: Double]) throws -> Double {
        var parser = Parser(tokens: tokens, environment: environment)
        let result = try parser.parseTernary()

        guard parser.isAtEnd else {
            throw RenderError.malformedPage("expression not fully parsed")
        }

        return result
    }

    // MARK: - Tokenizing

    /// Splits `source` into tokens.
    private static func tokenize(_ source: String) throws -> [Token] {
        var tokens: [Token] = []
        let characters = Array(source)
        var index = 0

        while index < characters.count {
            let character = characters[index]

            if character.isWhitespace {
                index += 1
            } else if character.isNumber || character == "." {
                var text = ""

                while index < characters.count, characters[index].isNumber || characters[index] == "." {
                    text.append(characters[index])
                    index += 1
                }

                guard let number = Double(text) else {
                    throw RenderError.malformedPage("not a number: \(text)")
                }

                tokens.append(.number(number))
            } else if character.isLetter || character == "_" {
                var text = ""

                while index < characters.count,
                    characters[index].isLetter || characters[index].isNumber || characters[index] == "_"
                {
                    text.append(characters[index])
                    index += 1
                }

                tokens.append(.identifier(text))
            } else {
                // Two-character operators come first, otherwise "<=" becomes
                // "<".
                let pair = index + 1 < characters.count ? String([character, characters[index + 1]]) : ""

                if ["||", "&&", "<=", ">=", "==", "!="].contains(pair) {
                    tokens.append(.symbol(pair))
                    index += 2
                } else {
                    tokens.append(.symbol(String(character)))
                    index += 1
                }
            }
        }

        return tokens
    }

    // MARK: - Parsing the expression

    /// A recursive-descent parser over the tokens, evaluating as it goes.
    private struct Parser {
        /// The tokens to parse.
        let tokens: [Token]
        /// The values of the names the expression may use.
        let environment: [String: Double]
        /// The index of the next token.
        var position = 0

        /// Whether every token has been consumed.
        var isAtEnd: Bool { position >= tokens.count }

        /// Consumes `symbol` if it is the next token, and tells whether it did.
        private mutating func match(_ symbol: String) -> Bool {
            guard position < tokens.count, tokens[position] == .symbol(symbol) else { return false }

            position += 1
            return true
        }

        /// Parses a ternary conditional, the loosest-binding form.
        mutating func parseTernary() throws -> Double {
            let condition = try parseOr()

            guard match("?") else { return condition }

            let whenTrue = try parseTernary()

            guard match(":") else {
                throw RenderError.malformedPage("ternary operator without a colon")
            }

            let whenFalse = try parseTernary()
            return condition != 0 ? whenTrue : whenFalse
        }

        /// Parses a chain of `||`.
        private mutating func parseOr() throws -> Double {
            var left = try parseAnd()

            while match("||") {
                let right = try parseAnd()
                left = (left != 0 || right != 0) ? 1 : 0
            }

            return left
        }

        /// Parses a chain of `&&`.
        private mutating func parseAnd() throws -> Double {
            var left = try parseComparison()

            while match("&&") {
                let right = try parseComparison()
                left = (left != 0 && right != 0) ? 1 : 0
            }

            return left
        }

        /// Parses a comparison.
        private mutating func parseComparison() throws -> Double {
            let left = try parseAdditive()

            for symbol in ["<=", ">=", "==", "!=", "<", ">"] where match(symbol) {
                let right = try parseAdditive()

                switch symbol {
                case "<=": return left <= right ? 1 : 0
                case ">=": return left >= right ? 1 : 0
                case "==": return left == right ? 1 : 0
                case "!=": return left != right ? 1 : 0
                case "<": return left < right ? 1 : 0
                default: return left > right ? 1 : 0
                }
            }

            return left
        }

        /// Parses a chain of `+` and `-`.
        private mutating func parseAdditive() throws -> Double {
            var left = try parseMultiplicative()

            while true {
                if match("+") {
                    left += try parseMultiplicative()
                } else if match("-") {
                    left -= try parseMultiplicative()
                } else {
                    return left
                }
            }
        }

        /// Parses a chain of `*` and `/`.
        private mutating func parseMultiplicative() throws -> Double {
            var left = try parseUnary()

            while true {
                if match("*") {
                    left *= try parseUnary()
                } else if match("/") {
                    let divisor = try parseUnary()
                    // Division by zero in a template is no reason to bring
                    // the page down.
                    left = divisor == 0 ? 0 : left / divisor
                } else {
                    return left
                }
            }
        }

        /// Parses a unary `-` or `+`.
        private mutating func parseUnary() throws -> Double {
            if match("-") { return -(try parseUnary()) }

            if match("+") { return try parseUnary() }

            return try parsePrimary()
        }

        /// Parses a number, a name or a parenthesised expression.
        private mutating func parsePrimary() throws -> Double {
            guard position < tokens.count else {
                throw RenderError.malformedPage("expression ended unexpectedly")
            }

            if match("(") {
                let value = try parseTernary()

                guard match(")") else {
                    throw RenderError.malformedPage("unclosed parenthesis")
                }

                return value
            }

            switch tokens[position] {
            case .number(let value):
                position += 1
                return value
            case .identifier(let name):
                position += 1

                guard let value = environment[name] else {
                    throw RenderError.malformedPage("unknown name: \(name)")
                }

                return value
            case .symbol(let symbol):
                throw RenderError.malformedPage("unexpected symbol: \(symbol)")
            }
        }
    }
}

extension TemplateValue {
    /// The number in a given environment.
    public func resolved(in environment: [String: Double]) throws -> Double {
        switch self {
        case .number(let value): value
        case .expression(let source): try TemplateExpression.compiled(source).value(in: environment)
        }
    }
}
