import std:text as text_api
import std:assets as assets
import std:code as code_api
import std:document as document_api
import std:themes/default as base
import std:theme as { Theme }
import std:text as { TextStyle }

const theme: Theme = base::default_theme()
const body_style: TextStyle = theme.text with {
  size = 24
}

fn body_page_number(page: Page) -> String
  return to_string(page_index(page) - 1)
end

fn footer_number(page: Page) -> String
  return body_page_number(page) ++ "/" ++ to_string(page_count() - 1)
end

const footer: document_api::PageNumber = document_api::page_number(footer_number, theme.text)

page cover
  let title = place!(text_api::text("A reproducible reporting pipeline", theme.text with { size = 48 }))
  let subtitle = place!(text_api::text("Typed inputs, reusable displays, and document queries", theme.text with { size = 28 }))
  ~ title.left == page.left + 64
  ~ title.top == page.top - 184
  ~ subtitle.left == title.left
  ~ subtitle.top == title.bottom - 32
end

page contents
  let contents = toc!("Contents", with { entry = body_style }, body_page_number)
  let number = place!(footer)
  ~ contents.left == page.left + 64
  ~ contents.top == page.top - 56
  ~ number.right == page.right - 64
  ~ number.bottom == page.bottom + 28
end

page architecture
  let title = heading!("From source data to a slide", 1, theme.text)
  let explanation = place!(text_api::text(<<
### Keep the inputs explicit

- Read and validate source records.
- Keep content and style in immutable values.
- Reuse the same definition across pages.

**Placement** gives each use its own identity and position.
>>, body_style))
  let chart = place!(assets::image("../layout/practical/diagram.svg", theme.image with { scale = 0.7 }))
  let number = place!(footer)
  ~ title.left == page.left + 64
  ~ title.top == page.top - 56
  ~ explanation.left == title.left
  ~ explanation.top == title.bottom - 48
  ~ explanation.width == 540
  ~ chart.left == page.left + 720
  ~ chart.top == explanation.top
  ~ number.right == page.right - 64
  ~ number.bottom == page.bottom + 28
end

page implementation
  let title = heading!("Reuse one definition across pages", 1, theme.text)
  let program = place!(code_api::Code {
    source = <<
def compile_report(source):
    records = read_records(source)
    valid = validate(records)
    return build_slides(valid)
>>
    language = "python"
    style = theme.code with { size = 22 }
  })
  let architecture = first(select<Heading>(current_document()))
  let reference = place!(text_api::text("See the architecture on page " ++ body_page_number(architecture.page) ++ ".", body_style))
  let number = place!(footer)
  ~ title.left == page.left + 64
  ~ title.top == page.top - 56
  ~ program.left == title.left
  ~ program.top == title.bottom - 40
  ~ reference.left == program.left
  ~ reference.top == program.bottom - 40
  ~ number.right == page.right - 64
  ~ number.bottom == page.bottom + 28
end
