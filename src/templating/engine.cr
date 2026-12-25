# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../util/bounded_cache"

module Facet
  module Templating
    # Compile-cache and render entry point around Crinja.
    #
    # One shared `Crinja` environment serves every template. Compile and
    # render are serialised on a mutex — a render is microseconds, and the
    # callers already hold a database transaction, so contention is not a
    # factor.
    module Engine
      DEFAULT_MAX_ENTRIES      =           512
      DEFAULT_MAX_SOURCE_BYTES = 1_048_576_i64

      @@mutex = Mutex.new(:checked)
      @@cache = Util::BoundedCache(String, Crinja::Template).new(
        max_entries: DEFAULT_MAX_ENTRIES,
        max_weight: DEFAULT_MAX_SOURCE_BYTES,
      )
      @@env : Crinja? = nil

      # Replaces the compile-cache bounds and clears cached templates. Call
      # this during boot before template traffic starts. A source over the
      # byte bound still compiles and renders, but is not retained.
      def self.configure(
        max_entries : Int32 = DEFAULT_MAX_ENTRIES,
        max_source_bytes : Int64 = DEFAULT_MAX_SOURCE_BYTES,
      ) : Nil
        raise ArgumentError.new("max_entries must be positive") unless max_entries > 0
        if max_source_bytes <= 0
          raise ArgumentError.new("max_source_bytes must be positive")
        end

        @@mutex.synchronize do
          @@cache = Util::BoundedCache(String, Crinja::Template).new(
            max_entries: max_entries,
            max_weight: max_source_bytes,
          )
        end
        nil
      end

      # Collects the root variable names referenced by a template, for
      # authoring-time validation. Walks `{{ ... }}` expressions and the
      # arguments of supported tags (`if`, `elif`, `for`, `set`, `with`,
      # `filter`, `do`, `autoescape`). Locals introduced by `for`, `set`,
      # and `with` are excluded; their right-hand expressions and conditions
      # are still inspected. Raises `Error` when a tag argument cannot be
      # parsed or the tag is not supported by inspection.
      def self.roots(source : String) : Array(String)
        template = compile(source)
        acc = Set(String).new
        collect(template.nodes, acc, Set(String).new)
        acc.to_a.sort
      end

      # Collects the full variable paths referenced by a template, for
      # authoring-time checks that must resolve a member path (a dotted
      # object path, a `content.<field>` access, or a string index). A path
      # is the literal identifier chain, e.g. `a.b` yields `["a", "b"]`.
      # Expressions that cannot form a literal chain yield their
      # sub-expression paths instead. Inspects `{{ ... }}` expressions and
      # tag argument expressions; raises `Error` when a tag argument cannot
      # be parsed or the tag is not supported by inspection. Locals
      # introduced by `for`, `set`, and `with` are excluded.
      def self.paths(source : String) : Array(Array(String))
        template = compile(source)
        acc = Set(Array(String)).new
        collect_paths(template.nodes, acc, Set(String).new)
        acc.to_a.sort!
      end

      # Compiles (or fetches from cache) a template. Raises `Error` on
      # invalid syntax.
      def self.compile(source : String) : Crinja::Template
        fetch_or_compile(source)
      end

      # Renders a template with the given bindings. Raises `Error` on
      # runtime failures.
      def self.render(source : String, bindings : Crinja::Variables) : String
        template = fetch_or_compile(source)
        @@mutex.synchronize do
          begin
            template.render(bindings)
          rescue ex : Crinja::Error
            raise Error.new("Template render failed for #{source.inspect}: #{ex.message}")
          end
        end
      end

      # The environment is built lazily on first use, under the same lock as
      # compilation and cache access. Failed compiles never reach the cache.
      private def self.fetch_or_compile(source : String) : Crinja::Template
        @@mutex.synchronize do
          cached = @@cache.get(source)
          return cached if cached

          env = (@@env ||= build_env)

          template = begin
            env.from_string(source)
          rescue ex : Crinja::Error
            raise Error.new("Invalid template #{source.inspect}: #{ex.message}")
          end
          @@cache.put(source, template, source.bytesize.to_i64)
          template
        end
      end

      # One environment, autoescape off — templates produce plain text.
      #
      # Crinja 0.9.0 bug: the `config.autoescape = Bool` setter is inverted
      # (`false` turns autoescape ON, and every rendered string then goes
      # through `HTML.escape` — `'` becomes `&#39;`). Assign the
      # `Autoescape::DISABLED` constant directly. Do not use the Bool setter.
      private def self.build_env : Crinja
        e = Crinja.new
        # Templates are always built `from_string`; a hash loader keeps the
        # default `FileSystemLoader` (cwd) off the environment so a future
        # validation gap in the `include`/`extends`/`import` tag guards can
        # never read files from the working directory.
        e.loader = Crinja::Loader::HashLoader.new({} of String => String)
        e.config.autoescape = Crinja::Config::Autoescape::DISABLED
        e
      end

      private def self.collect(
        node : Crinja::AST::ASTNode,
        acc : Set(String),
        locals : Set(String),
      ) : Nil
        case node
        when Crinja::AST::NodeList
          node.children.each { |child| collect(child, acc, locals) }
        when Crinja::AST::PrintStatement
          collect_expression(node.expression, acc, locals)
        when Crinja::AST::TagNode
          collect_tag(node, acc, locals)
        when Crinja::AST::ExpressionNode
          collect_expression(node, acc, locals)
        end
      end

      private def self.collect_tag(
        node : Crinja::AST::TagNode,
        acc : Set(String),
        locals : Set(String),
      ) : Nil
        case node.name
        when "else", "raw"
          parse_without_arguments(node)
          collect(node.block, acc, locals)
        when "if"
          collect_expression(parse_tag_expression(node), acc, locals)
          collect_if_block(node.block, acc, locals)
        when "elif", "do", "autoescape"
          collect_expression(parse_tag_expression(node), acc, locals)
          collect(node.block, acc, locals)
        when "for"
          item_vars, collection, condition = parse_for_arguments(node)
          collect_expression(collection, acc, locals)
          body_locals = locals.dup
          item_vars.each { |name| body_locals << name }
          body_locals << Crinja::Tag::For::LOOP_VARIABLE
          collect_expression(condition, acc, body_locals) if condition
          collect_for_block(node.block, acc, locals, body_locals)
        when "set"
          if node.arguments.size == 2
            target = validate_block_set(node)
            collect(node.block, acc, locals)
            locals << target
          else
            parse_keyword_arguments(node).each do |identifier, expression|
              collect_expression(expression, acc, locals)
              locals << identifier.name
            end
          end
        when "with"
          keyword_arguments = parse_keyword_arguments(node)
          keyword_arguments.each_value { |expression| collect_expression(expression, acc, locals) }
          block_locals = locals.dup
          keyword_arguments.each_key { |identifier| block_locals << identifier.name }
          collect(node.block, acc, block_locals)
        when "filter"
          collect_expression(parse_filter_arguments(node), acc, locals)
          collect(node.block, acc, locals)
        else
          raise Error.new("Cannot check the dependencies of the '#{node.name}' tag — remove it or use a supported tag")
        end
      end

      # Walks an `if` block branch by branch. Each branch gets a copy of the
      # enclosing locals so a conditional `set` never shadows a document
      # field outside the branch; a local is merged back only when every
      # branch assigns it (the implicit empty branch counts when `else` is
      # absent).
      private def self.collect_if_block(
        block : Crinja::AST::NodeList,
        acc : Set(String),
        outer_locals : Set(String),
      ) : Nil
        branches = [] of Set(String)
        current = outer_locals.dup
        else_seen = false
        block.children.each do |child|
          if child.is_a?(Crinja::AST::TagNode) && (child.name == "elif" || child.name == "else")
            branches << current
            if child.name == "elif"
              collect_expression(parse_tag_expression(child), acc, outer_locals)
            else
              parse_without_arguments(child)
              else_seen = true
            end
            current = outer_locals.dup
          else
            collect(child, acc, current)
          end
        end
        branches << current
        branches << outer_locals.dup unless else_seen
        merge_guaranteed_locals(branches, outer_locals)
      end

      # Merges the names assigned in every branch back into `outer_locals`.
      private def self.merge_guaranteed_locals(branches : Array(Set(String)), outer_locals : Set(String)) : Nil
        return if branches.empty?
        guaranteed = branches.first.dup
        branches[1..].each { |branch| guaranteed &= branch }
        guaranteed.each { |name| outer_locals << name }
      end

      # Walks a `for` block: item variables and `loop` belong to the loop
      # body, while the `else` branch runs outside the per-iteration scope.
      private def self.collect_for_block(
        block : Crinja::AST::NodeList,
        acc : Set(String),
        outer_locals : Set(String),
        body_locals : Set(String),
      ) : Nil
        else_branch = false
        else_locals = outer_locals.dup
        block.children.each do |child|
          if child.is_a?(Crinja::AST::TagNode) && child.name == "else"
            parse_without_arguments(child)
            else_branch = true
            next
          end
          collect(child, acc, else_branch ? else_locals : body_locals)
        end
      end

      private def self.collect_expression(
        node : Crinja::AST::ASTNode,
        acc : Set(String),
        locals : Set(String),
      ) : Nil
        case node
        when Crinja::AST::Expressions, Crinja::AST::ExpressionList,
             Crinja::AST::ArrayLiteral, Crinja::AST::TupleLiteral
          node.children.each { |child| collect_expression(child, acc, locals) }
        when Crinja::AST::IdentifierLiteral
          acc << node.name unless locals.includes?(node.name)
        when Crinja::AST::MemberExpression, Crinja::AST::IndexExpression,
             Crinja::AST::FilterExpression, Crinja::AST::TestExpression,
             Crinja::AST::CallExpression, Crinja::AST::SplashOperator
          collect_target_expression(node, acc, locals)
        when Crinja::AST::BinaryExpression, Crinja::AST::ComparisonExpression
          collect_expression(node.left, acc, locals)
          collect_expression(node.right, acc, locals)
        when Crinja::AST::UnaryExpression
          collect_expression(node.right, acc, locals)
        when Crinja::AST::DictLiteral
          node.children.each do |key, value|
            collect_expression(key, acc, locals)
            collect_expression(value, acc, locals)
          end
        end
      end

      # Expressions that target another expression: attribute and index
      # access, filters, tests, and calls.
      private def self.collect_target_expression(
        node : Crinja::AST::ASTNode,
        acc : Set(String),
        locals : Set(String),
      ) : Nil
        case node
        when Crinja::AST::MemberExpression
          collect_expression(node.identifier, acc, locals)
        when Crinja::AST::IndexExpression
          collect_expression(node.identifier, acc, locals)
          collect_expression(node.argument, acc, locals)
        when Crinja::AST::FilterExpression, Crinja::AST::TestExpression
          collect_expression(node.target, acc, locals)
          collect_expression(node.argumentlist, acc, locals)
          node.keyword_arguments.each_value { |value| collect_expression(value, acc, locals) }
        when Crinja::AST::CallExpression
          # A bare identifier is a global function name (`range(3)`), not a
          # variable. An attribute call chain (`obj.fn()`) still yields its
          # root variable.
          collect_expression(node.identifier, acc, locals) unless node.identifier.is_a?(Crinja::AST::IdentifierLiteral)
          collect_expression(node.argumentlist, acc, locals)
          node.keyword_arguments.each_value { |value| collect_expression(value, acc, locals) }
        when Crinja::AST::SplashOperator
          collect_expression(node.right, acc, locals)
        end
      end

      private def self.collect_paths(
        node : Crinja::AST::ASTNode,
        acc : Set(Array(String)),
        locals : Set(String),
      ) : Nil
        case node
        when Crinja::AST::NodeList
          node.children.each { |child| collect_paths(child, acc, locals) }
        when Crinja::AST::PrintStatement
          collect_paths_expression(node.expression, acc, locals)
        when Crinja::AST::TagNode
          collect_paths_tag(node, acc, locals)
        when Crinja::AST::ExpressionNode
          collect_paths_expression(node, acc, locals)
        end
      end

      private def self.collect_paths_tag(
        node : Crinja::AST::TagNode,
        acc : Set(Array(String)),
        locals : Set(String),
      ) : Nil
        case node.name
        when "else", "raw"
          parse_without_arguments(node)
          collect_paths(node.block, acc, locals)
        when "if"
          collect_paths_expression(parse_tag_expression(node), acc, locals)
          collect_paths_if_block(node.block, acc, locals)
        when "elif", "do", "autoescape"
          collect_paths_expression(parse_tag_expression(node), acc, locals)
          collect_paths(node.block, acc, locals)
        when "for"
          item_vars, collection, condition = parse_for_arguments(node)
          collect_paths_expression(collection, acc, locals)
          body_locals = locals.dup
          item_vars.each { |name| body_locals << name }
          body_locals << Crinja::Tag::For::LOOP_VARIABLE
          collect_paths_expression(condition, acc, body_locals) if condition
          collect_paths_for_block(node.block, acc, locals, body_locals)
        when "set"
          if node.arguments.size == 2
            target = validate_block_set(node)
            collect_paths(node.block, acc, locals)
            locals << target
          else
            parse_keyword_arguments(node).each do |identifier, expression|
              collect_paths_expression(expression, acc, locals)
              locals << identifier.name
            end
          end
        when "with"
          keyword_arguments = parse_keyword_arguments(node)
          keyword_arguments.each_value { |expression| collect_paths_expression(expression, acc, locals) }
          block_locals = locals.dup
          keyword_arguments.each_key { |identifier| block_locals << identifier.name }
          collect_paths(node.block, acc, block_locals)
        when "filter"
          collect_paths_expression(parse_filter_arguments(node), acc, locals)
          collect_paths(node.block, acc, locals)
        else
          raise Error.new("Cannot check the dependencies of the '#{node.name}' tag — remove it or use a supported tag")
        end
      end

      # Path-walker counterpart of `collect_if_block`: branch-local
      # assignments stay inside their branch, and only guaranteed
      # assignments merge back into the enclosing scope.
      private def self.collect_paths_if_block(
        block : Crinja::AST::NodeList,
        acc : Set(Array(String)),
        outer_locals : Set(String),
      ) : Nil
        branches = [] of Set(String)
        current = outer_locals.dup
        else_seen = false
        block.children.each do |child|
          if child.is_a?(Crinja::AST::TagNode) && (child.name == "elif" || child.name == "else")
            branches << current
            if child.name == "elif"
              collect_paths_expression(parse_tag_expression(child), acc, outer_locals)
            else
              parse_without_arguments(child)
              else_seen = true
            end
            current = outer_locals.dup
          else
            collect_paths(child, acc, current)
          end
        end
        branches << current
        branches << outer_locals.dup unless else_seen
        merge_guaranteed_locals(branches, outer_locals)
      end

      private def self.collect_paths_for_block(
        block : Crinja::AST::NodeList,
        acc : Set(Array(String)),
        outer_locals : Set(String),
        body_locals : Set(String),
      ) : Nil
        else_branch = false
        else_locals = outer_locals.dup
        block.children.each do |child|
          if child.is_a?(Crinja::AST::TagNode) && child.name == "else"
            parse_without_arguments(child)
            else_branch = true
            next
          end
          collect_paths(child, acc, else_branch ? else_locals : body_locals)
        end
      end

      private def self.collect_paths_expression(
        node : Crinja::AST::ASTNode,
        acc : Set(Array(String)),
        locals : Set(String),
      ) : Nil
        case node
        when Crinja::AST::Expressions, Crinja::AST::ExpressionList,
             Crinja::AST::ArrayLiteral, Crinja::AST::TupleLiteral
          node.children.each { |child| collect_paths_expression(child, acc, locals) }
        when Crinja::AST::IdentifierLiteral
          acc << [node.name] unless locals.includes?(node.name)
        when Crinja::AST::MemberExpression, Crinja::AST::IndexExpression,
             Crinja::AST::FilterExpression, Crinja::AST::TestExpression,
             Crinja::AST::CallExpression, Crinja::AST::SplashOperator
          collect_target_paths(node, acc, locals)
        when Crinja::AST::BinaryExpression, Crinja::AST::ComparisonExpression
          collect_paths_expression(node.left, acc, locals)
          collect_paths_expression(node.right, acc, locals)
        when Crinja::AST::UnaryExpression
          collect_paths_expression(node.right, acc, locals)
        when Crinja::AST::DictLiteral
          node.children.each do |key, value|
            collect_paths_expression(key, acc, locals)
            collect_paths_expression(value, acc, locals)
          end
        end
      end

      private def self.collect_target_paths(
        node : Crinja::AST::ASTNode,
        acc : Set(Array(String)),
        locals : Set(String),
      ) : Nil
        case node
        when Crinja::AST::MemberExpression
          if base = expression_path(node.identifier)
            acc << base + [node.member.name] unless locals.includes?(base.first)
          else
            collect_paths_expression(node.identifier, acc, locals)
          end
        when Crinja::AST::IndexExpression
          if (base = expression_path(node.identifier)) && (lit = node.argument.as?(Crinja::AST::StringLiteral))
            acc << base + [lit.value] unless locals.includes?(base.first)
          else
            collect_paths_expression(node.identifier, acc, locals)
            collect_paths_expression(node.argument, acc, locals)
          end
        when Crinja::AST::FilterExpression, Crinja::AST::TestExpression
          collect_paths_expression(node.target, acc, locals)
          collect_paths_arguments(node, acc, locals)
        when Crinja::AST::CallExpression
          collect_paths_expression(node.identifier, acc, locals) unless node.identifier.is_a?(Crinja::AST::IdentifierLiteral)
          collect_paths_arguments(node, acc, locals)
        when Crinja::AST::SplashOperator
          collect_paths_expression(node.right, acc, locals)
        end
      end

      private def self.collect_paths_arguments(
        node,
        acc : Set(Array(String)),
        locals : Set(String),
      ) : Nil
        collect_paths_expression(node.argumentlist, acc, locals)
        node.keyword_arguments.each_value { |value| collect_paths_expression(value, acc, locals) }
      end

      private def self.parse_without_arguments(node : Crinja::AST::TagNode) : Nil
        begin
          parser = Crinja::Tag::ArgumentsParser.new(node.arguments, config)
          parser.close
        rescue ex : Crinja::Error
          raise Error.new("Invalid arguments in the '#{node.name}' tag: #{ex.message}")
        end
      end

      private def self.validate_block_set(node : Crinja::AST::TagNode) : String
        begin
          parser = Crinja::Tag::ArgumentsParser.new(node.arguments, config)
          name = parser.expect_identifier
          parser.close
          name
        rescue ex : Crinja::Error
          raise Error.new("Invalid arguments in the '#{node.name}' tag: #{ex.message}")
        end
      end

      private def self.parse_tag_expression(node : Crinja::AST::TagNode) : Crinja::AST::ExpressionNode
        begin
          parser = Crinja::Tag::ArgumentsParser.new(node.arguments, config)
          expression = parser.parse_expression
          parser.close
          expression
        rescue ex : Crinja::Error
          raise Error.new("Invalid arguments in the '#{node.name}' tag: #{ex.message}")
        end
      end

      private def self.parse_for_arguments(
        node : Crinja::AST::TagNode,
      ) : {Array(String), Crinja::AST::ExpressionNode, Crinja::AST::ExpressionNode?}
        begin
          ForTagParser.new(node.arguments, config).parse_arguments
        rescue ex : Crinja::Error
          raise Error.new("Invalid arguments in the '#{node.name}' tag: #{ex.message}")
        end
      end

      private def self.parse_keyword_arguments(
        node : Crinja::AST::TagNode,
      ) : Hash(Crinja::AST::IdentifierLiteral, Crinja::AST::ExpressionNode)
        begin
          parser = Crinja::Tag::ArgumentsParser.new(node.arguments, config)
          assignments = parser.parse_keyword_list
          parser.close
          assignments
        rescue ex : Crinja::Error
          raise Error.new("Invalid arguments in the '#{node.name}' tag: #{ex.message}")
        end
      end

      private def self.parse_filter_arguments(
        node : Crinja::AST::TagNode,
      ) : Crinja::AST::ExpressionNode
        begin
          FilterTagParser.new(node.arguments, config).parse_filter_tag
        rescue ex : Crinja::Error
          raise Error.new("Invalid arguments in the '#{node.name}' tag: #{ex.message}")
        end
      end

      private def self.config : Crinja::Config
        @@mutex.synchronize do
          (@@env ||= build_env).config
        end
      end

      private class ForTagParser < Crinja::Tag::ArgumentsParser
        def parse_arguments : {Array(String), Crinja::AST::ExpressionNode, Crinja::AST::ExpressionNode?}
          item_vars = parse_identifier_list
          item_vars.each do |identifier|
            if identifier.name == Crinja::Tag::For::LOOP_VARIABLE
              raise Crinja::TemplateSyntaxError.new(identifier, "cannot use reserved name `loop` as item variable in for loop")
            end
          end
          expect Crinja::Parser::Token::Kind::IDENTIFIER, "in"
          collection = parse_expression
          condition : Crinja::AST::ExpressionNode? = nil
          if_token Crinja::Parser::Token::Kind::IDENTIFIER, "if" do
            next_token
            condition = parse_expression
          end
          if_token Crinja::Parser::Token::Kind::IDENTIFIER, "recursive" do
            next_token
          end
          close
          {item_vars.map(&.name), collection, condition}
        end
      end

      private class FilterTagParser < Crinja::Tag::ArgumentsParser
        def parse_filter_tag : Crinja::AST::ExpressionNode
          left = Crinja::AST::ValuePlaceholder.new(Crinja::Value.new(nil)).at(current_token.location)
          loop do
            identifier = parse_identifier
            if current_token.kind == Crinja::Parser::Token::Kind::LEFT_PAREN
              next_token
              call = parse_call_expression(identifier)
            else
              call = parse_call_expression(identifier, with_parenthesis: false)
            end
            left = Crinja::AST::FilterExpression.new(left, identifier, call.argumentlist, call.keyword_arguments).at(left, call)
            break if current_token.kind != Crinja::Parser::Token::Kind::PIPE
            next_token
          end
          close
          left
        end
      end

      # Builds the literal path for an identifier/member/string-index chain,
      # or nil when the expression is not such a chain.
      private def self.expression_path(node : Crinja::AST::ASTNode) : Array(String)?
        case node
        when Crinja::AST::IdentifierLiteral
          [node.name]
        when Crinja::AST::MemberExpression
          base = expression_path(node.identifier)
          base ? base + [node.member.name] : nil
        when Crinja::AST::IndexExpression
          base = expression_path(node.identifier)
          lit = node.argument.as?(Crinja::AST::StringLiteral)
          base && lit ? base + [lit.value] : nil
        else
          nil
        end
      end
    end
  end
end
