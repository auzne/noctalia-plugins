--!nonstrict
-- Bar widget that opens the video wallpaper picker.

local glyph = noctalia.getConfig("glyph")

local function render()
  barWidget.setGlyph(glyph)
  barWidget.setTooltip(noctalia.tr("title"))
end

function update()
  render()
end

function onClick()
  noctalia.togglePanel("auzne/video-wallpaper:picker")
end

render()
