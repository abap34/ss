;; Standalone LaTeX, typeset as an image. The style patch applies to the
;; page theme's latex style. Text typesets `$...$` and `$$...$$` itself.
import std:internal/style using *
import std:internal/style using { LatexConfig, LatexEngine }
import std:internal/content as content

type Latex {
  source: String
  style: Patch<ImageStyle> = with {}
  latex_config: LatexConfig = LatexConfig {}
  min_height: Number = 30
}

fn display(self: Placed<Latex>) -> content::Image
  return content::Image {
    source = content::ImageSource {
      kind = content::ImageSourceKind.latex
      source = self.value.source
      latex_config = self.value.latex_config
      min_height = self.value.min_height
    }
    style = self.page.theme.latex with self.value.style
  }
end

fn/! latex(source: String, style: Patch<ImageStyle> = with {}, latex_config: LatexConfig = LatexConfig {}, min_height: Number = 30) -> Latex
  return Latex { source = source, style = style, latex_config = latex_config, min_height = min_height }
end
