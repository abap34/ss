;; Code blocks with syntax highlighting. The style patch applies to the page
;; theme's code style; the palettes below are patches of it, as in
;; `code(source, style = monokai)` or `theme(with { code with monokai })`.
import std:internal/kernel using *
import std:internal/style using *
import std:internal/style using { CodeStyle, SyntaxColors }
import std:internal/content as content

type Code {
  source: String
  language: String = "plain"
  highlight_lines: String = ""
  style: Patch<CodeStyle> = with {}
}

fn display(self: Placed<Code>) -> content::Text
  return content::Text {
    content = content::TextContent {
      kind = content::TextContentKind.code
      source = self.value.source
      language = self.value.language
      highlight_lines = self.value.highlight_lines
    }
    code = self.value.style
    semantics = content::TextSemantics { role = content::SemanticRole.code }
  }
end

fn/! code(source: String, language: String = "plain", style: Patch<CodeStyle> = with {}, highlight_lines: String = "") -> Code
  return Code { source = source, language = language, style = style, highlight_lines = highlight_lines }
end

fn/! code_file(path: String, language: String = "plain", style: Patch<CodeStyle> = with {}, highlight_lines: String = "") -> Code
  return code(read_text(path), language, style, highlight_lines)
end

const github_light: Patch<CodeStyle> = with {
  colors = github_light_colors
  box.fill = Fill { kind = FillKind.solid, color = c"#f6f8fa" }
  box.stroke = Stroke { color = c"#d0d7de", width = 1 }
}

const github_dark: Patch<CodeStyle> = with {
  colors = SyntaxColors {
    plain = c"#c9d1d9"
    keyword = c"#ff7b72"
    function = c"#d2a8ff"
    type_name = c"#ffa657"
    constant = c"#79c0ff"
    number = c"#79c0ff"
    variable = c"#c9d1d9"
    operator = c"#79c0ff"
    comment = c"#8b949e"
    string = c"#a5d6ff"
    addition = c"#7ee787"
    deletion = c"#ff7b72"
    change = c"#d29922"
    addition_fill = c"#0f2d1a"
    deletion_fill = c"#3d1c1e"
    change_fill = c"#392e12"
  }
  box.fill = Fill { kind = FillKind.solid, color = c"#0d1117" }
  box.stroke = Stroke { color = c"#30363d", width = 1 }
}

const solarized_light: Patch<CodeStyle> = with {
  colors = SyntaxColors {
    plain = c"#657b83"
    keyword = c"#859900"
    function = c"#268bd2"
    type_name = c"#b58900"
    constant = c"#2aa198"
    number = c"#d33682"
    variable = c"#657b83"
    operator = c"#859900"
    comment = c"#93a1a1"
    string = c"#2aa198"
    addition = c"#859900"
    deletion = c"#dc322f"
    change = c"#b58900"
    addition_fill = c"#e8edce"
    deletion_fill = c"#f8ded5"
    change_fill = c"#f5e9c7"
  }
  box.fill = Fill { kind = FillKind.solid, color = c"#fdf6e3" }
  box.stroke = Stroke { color = c"#eee8d5", width = 1 }
}

const solarized_dark: Patch<CodeStyle> = with {
  colors = SyntaxColors {
    plain = c"#839496"
    keyword = c"#859900"
    function = c"#268bd2"
    type_name = c"#b58900"
    constant = c"#2aa198"
    number = c"#d33682"
    variable = c"#839496"
    operator = c"#859900"
    comment = c"#586e75"
    string = c"#2aa198"
    addition = c"#859900"
    deletion = c"#dc322f"
    change = c"#b58900"
    addition_fill = c"#203b28"
    deletion_fill = c"#3f2830"
    change_fill = c"#3b3820"
  }
  box.fill = Fill { kind = FillKind.solid, color = c"#002b36" }
  box.stroke = Stroke { color = c"#073642", width = 1 }
}

const one_dark: Patch<CodeStyle> = with {
  colors = SyntaxColors {
    plain = c"#abb2bf"
    keyword = c"#c678dd"
    function = c"#61afef"
    type_name = c"#e5c07b"
    constant = c"#d19a66"
    number = c"#d19a66"
    variable = c"#abb2bf"
    operator = c"#56b6c2"
    comment = c"#5c6370"
    string = c"#98c379"
    addition = c"#98c379"
    deletion = c"#e06c75"
    change = c"#e5c07b"
    addition_fill = c"#303e32"
    deletion_fill = c"#462f35"
    change_fill = c"#454034"
  }
  box.fill = Fill { kind = FillKind.solid, color = c"#282c34" }
  box.stroke = Stroke { color = c"#3e4451", width = 1 }
}

const monokai: Patch<CodeStyle> = with {
  colors = SyntaxColors {
    plain = c"#f8f8f2"
    keyword = c"#f92672"
    function = c"#a6e22e"
    type_name = c"#66d9ef"
    constant = c"#ae81ff"
    number = c"#ae81ff"
    variable = c"#f8f8f2"
    operator = c"#f92672"
    comment = c"#75715e"
    string = c"#e6db74"
    addition = c"#a6e22e"
    deletion = c"#f92672"
    change = c"#e6db74"
    addition_fill = c"#354025"
    deletion_fill = c"#482735"
    change_fill = c"#45412b"
  }
  box.fill = Fill { kind = FillKind.solid, color = c"#272822" }
  box.stroke = Stroke { color = c"#49483e", width = 1 }
}
