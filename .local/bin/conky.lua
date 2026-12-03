-- Draw task panels for conky.bash, which supplies the data and starts conky.

require 'cairo'
pcall(require, 'cairo_xlib') -- part of 'cairo' in older versions of conky

local style = {
    -- Name the weight as part of the family, as listed by "fc-list : family".
    font = 'Inter Nerd Font Propo Display Regular',
    title_size = 24,
    head_size = 17,
    text_size = 16,
    line = 1.45, -- line height, as a multiple of the font size
    margin = 6, -- around the panels, inside the window
    gap = 24, -- between panels
    slope = 28, -- size of the sloped corners
    bar = 52, -- height of the title bar
    pad = 22, -- inside the panels
    border = 3, -- width of the outer lines
    bevel = 7, -- width of the bevelled edge
    inner = 1, -- width of the inner lines
    inset = 5, -- space between the inner lines and the bevel or title bar line
    stripes = 10, -- height of the striped bar along the bottom
    stripe = 3, -- horizontal width of each diagonal stripe
    -- Duration bars behind each task, shown for today and tomorrow.
    duration = 16, -- height
    duration_stripe = 2, -- horizontal width of each diagonal stripe
}

-- {red, green, blue, alpha}; lower the alpha of "panel" and "title_bar" for
-- more transparency.
local colour = {
    panel = {0.07, 0.08, 0.11, 0.68},
    title_bar = {0.16, 0.18, 0.24, 0.72},
    border = {0.45, 0.80, 0.35, 0.9},
    inner = {0.45, 0.80, 0.35, 0.45},
    -- The two alternating shades of the striped bar.
    stripe_dark = {0.03, 0.03, 0.04, 0.90},
    stripe_light = {0.36, 0.37, 0.40, 0.90},
    -- The two alternating shades of the duration bars.
    duration_dark = {0.08, 0.22, 0.06, 0.50},
    duration_light = {0.24, 0.48, 0.17, 0.50},
    -- Bevelled edges, lit from the top left.
    bevel = {
        top = {0.80, 0.97, 0.68, 0.60},
        top_slope = {0.60, 0.88, 0.48, 0.50},
        right = {0.17, 0.37, 0.12, 0.75},
        bottom = {0.08, 0.22, 0.06, 0.85},
        bottom_slope = {0.17, 0.37, 0.12, 0.70},
        left = {0.64, 0.88, 0.52, 0.50},
    },
    title = {0.96, 0.96, 0.97, 1},
    head = {0.62, 0.76, 0.95, 1},
    note = {0.62, 0.64, 0.68, 1},
    P1 = {1.00, 0.50, 0.47, 1},
    P2 = {0.96, 0.78, 0.42, 1},
    P3 = {0.66, 0.68, 0.72, 1},
    normal = {0.90, 0.91, 0.93, 1},
}

local script = os.getenv('TASKS_SCRIPT')
local refresh = tonumber(os.getenv('TASKS_REFRESH')) or 30
local panels, loaded = {}, 0

local function quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- Read the output of "conky.bash --render", at most once every "refresh"
-- seconds.
local function load_panels()
    if os.time() - loaded < refresh then return end
    loaded = os.time()

    local pipe = io.popen('bash ' .. quote(script) .. ' --render')
    local new = {}
    for row in pipe:lines() do
        local kind, rest = row:match('^(%u)\t(.*)$')
        if kind == 'P' then
            new[#new + 1] = {title = rest, head = '', rows = {},
                bars = rest == 'TODAY' or rest == 'TOMORROW'}
        elseif kind == 'H' and #new > 0 then
            new[#new].head = rest
        elseif kind and #new > 0 then
            local rows = new[#new].rows
            if kind == 'I' then
                local indent, state, text = rest:match('^(%d)\t(.)\t(.*)$')
                if text then
                    rows[#rows + 1] = {kind = kind, text = text,
                        indent = tonumber(indent), state = state}
                end
            else
                rows[#rows + 1] = {kind = kind, text = rest}
            end
        end
    end
    pipe:close()
    panels = new
end

local function set_font(cr, size)
    cairo_select_font_face(cr, style.font, CAIRO_FONT_SLANT_NORMAL,
        CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, size)
end

local function set_colour(cr, c)
    cairo_set_source_rgba(cr, c[1], c[2], c[3], c[4])
end

local extents = cairo_text_extents_t:create()

local function text_width(cr, text)
    cairo_text_extents(cr, text, extents)
    return extents.x_advance
end

-- Split text into lines no wider than "width" in the current font.
local function wrap(cr, text, width)
    local lines, current = {}, nil
    for word in text:gmatch('%S+') do
        local longer = current and (current .. ' ' .. word) or word
        if current and text_width(cr, longer) > width then
            lines[#lines + 1] = current
            current = word
        else
            current = longer
        end
    end
    lines[#lines + 1] = current
    return lines
end

-- Separate a duration estimate such as "(1.5h)" or "(about 20h)" from the
-- rest of the text.
local function split_estimate(text)
    for _, pattern in ipairs({'%s*%(([%d%.]+h)%)', '%s*%((about [%d%.]+h)%)'}) do
        local first, last, estimate = text:find(pattern)
        if first then
            return text:sub(1, first - 1) .. text:sub(last + 1), estimate
        end
    end
    return text, nil
end

-- Positions of everything in a panel body, relative to the top of the body.
local function layout(cr, rows, width, bars)
    local ops, y = {}, style.pad * 0.6

    local function add(text, x, size, c)
        y = y + size * style.line
        ops[#ops + 1] = {text = text, x = x, y = y - size * 0.4,
            size = size, colour = c}
    end

    for _, row in ipairs(rows) do
        if row.kind == 'N' then
            set_font(cr, style.text_size)
            for _, line in ipairs(wrap(cr, row.text, width)) do
                add(line, 0, style.text_size, colour.note)
            end
        else
            -- A leading priority such as "P1" colours the bullet, and goes in
            -- the right-hand column with any estimate.
            local priority, body = row.text:match('^(P[123])%s+(.*)$')
            local c = colour.normal
            local mark_colour = colour[priority] or c
            local x = row.indent * 20
            local hang = x + 18
            set_font(cr, style.text_size)
            local text, estimate = split_estimate(body or row.text)
            local aside = estimate
            if priority then
                aside = estimate and (priority .. '  ' .. estimate) or priority
            end
            local taken = aside and text_width(cr, aside) or 0
            local room = width - hang - (aside and taken + 14 or 0)
            local first = #ops + 1 -- where this task's drawing starts
            for n, line in ipairs(wrap(cr, text, room)) do
                add(line, hang, style.text_size, c)
                if n == 1 then
                    local marks = {['~'] = '~', ['!'] = '!'}
                    ops[#ops + 1] = {text = marks[row.state] or '•',
                        x = x, y = ops[#ops].y, size = style.text_size,
                        colour = mark_colour}
                    if aside then
                        ops[#ops + 1] = {text = aside, x = width - taken,
                            y = ops[#ops].y, size = style.text_size,
                            colour = c}
                    end
                end
            end
            local hours = estimate and tonumber(estimate:match('[%d%.]+'))
            if bars and hours then
                -- Drawn before the text, so behind it, and centred on the
                -- first line.
                local middle = ops[first].y - style.text_size * 0.36
                table.insert(ops, first,
                    {hours = hours, y = middle - style.duration / 2})
            end
            y = y + 3
        end
    end

    return ops, y + style.pad * 1.2
end

local function polygon(cr, points)
    cairo_new_path(cr)
    cairo_move_to(cr, points[1][1], points[1][2])
    for i = 2, #points do
        cairo_line_to(cr, points[i][1], points[i][2])
    end
    cairo_close_path(cr)
end

-- Corners of a rectangle with its top right and bottom left corners cut on a
-- slope, moved inwards by "d". In order, clockwise from the top left.
local function corners(x, y, w, h, d)
    local s = style.slope
    local t = d * (math.sqrt(2) - 1) -- keeps sloped edges "d" apart
    return {
        {x + d, y + d},
        {x + w - s - t, y + d},
        {x + w - d, y + s + t},
        {x + w - d, y + h - d},
        {x + s + t, y + h - d},
        {x + d, y + h - s - t},
    }
end

local function draw_bevel(cr, x, y, w, h)
    local outer = corners(x, y, w, h, 0)
    local inner = corners(x, y, w, h, style.bevel)
    -- one shade for each edge, in the order of the corners
    local shades = {'top', 'top_slope', 'right', 'bottom', 'bottom_slope',
        'left'}
    for i, shade in ipairs(shades) do
        local j = i % #shades + 1
        polygon(cr, {outer[i], outer[j], inner[j], inner[i]})
        set_colour(cr, colour.bevel[shade])
        cairo_fill(cr)
    end
end

-- Thin lines just inside the title bar and the body.
local function draw_inner_lines(cr, x, y, w, h, bar)
    local c = corners(x, y, w, h, style.bevel + style.inset)
    local above = y + bar - style.inset
    local below = y + bar + style.inset
    -- The body stops above the striped bar, partway down the sloped corner.
    local bottom = y + h - style.bevel - style.stripes - style.inset
    local left, slope_top = c[1][1], c[6][2]
    set_colour(cr, colour.inner)
    cairo_set_line_width(cr, style.inner)
    polygon(cr, {c[1], c[2], c[3], {c[3][1], above}, {c[1][1], above}})
    cairo_stroke(cr)
    polygon(cr, {{left, below}, {c[4][1], below}, {c[4][1], bottom},
        {left + bottom - slope_top, bottom}, c[6]})
    cairo_stroke(cr)
end

-- A bar of upward diagonal stripes, with a thin line along the top.
local function striped_bar(cr, x, top, w, h, stripe, dark, light)
    local base = top + h

    cairo_save(cr)
    cairo_rectangle(cr, x, top, w, h)
    cairo_clip(cr)
    set_colour(cr, dark)
    cairo_paint(cr)
    -- Only the light stripes are drawn, over the dark background. Replacing
    -- rather than blending keeps both equally transparent.
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE)
    set_colour(cr, light)
    for left = x - h, x + w, 2 * stripe do
        polygon(cr, {
            {left, base},
            {left + h, top},
            {left + h + stripe, top},
            {left + stripe, base},
        })
        cairo_fill(cr)
    end
    cairo_restore(cr)

    set_colour(cr, colour.border)
    cairo_set_line_width(cr, style.inner)
    cairo_move_to(cr, x, top)
    cairo_line_to(cr, x + w, top)
    cairo_stroke(cr)
end

-- The striped bar along the inside of the bottom bevel.
local function draw_stripes(cr, x, y, w, h)
    cairo_save(cr)
    polygon(cr, corners(x, y, w, h, style.bevel))
    cairo_clip(cr)
    striped_bar(cr, x + style.bevel, y + h - style.bevel - style.stripes,
        w - 2 * style.bevel, style.stripes, style.stripe,
        colour.stripe_dark, colour.stripe_light)
    cairo_restore(cr)
end

local function draw_panel(cr, panel, x, y, w, h, longest)
    local shape = corners(x, y, w, h, 0)

    -- The two fills must not overlap, or the title bar would be less
    -- transparent than intended.
    cairo_save(cr)
    polygon(cr, shape)
    cairo_clip(cr)
    set_colour(cr, colour.title_bar)
    cairo_rectangle(cr, x, y, w, style.bar)
    cairo_fill(cr)
    set_colour(cr, colour.panel)
    cairo_rectangle(cr, x, y + style.bar, w, h - style.bar)
    cairo_fill(cr)
    cairo_restore(cr)

    draw_stripes(cr, x, y, w, h)
    draw_bevel(cr, x, y, w, h)

    set_colour(cr, colour.border)
    cairo_set_line_width(cr, style.border)
    polygon(cr, shape)
    cairo_stroke(cr)
    cairo_move_to(cr, x + style.bevel, y + style.bar)
    cairo_line_to(cr, x + w - style.bevel, y + style.bar)
    cairo_stroke(cr)

    draw_inner_lines(cr, x, y, w, h, style.bar)

    set_font(cr, style.title_size)
    set_colour(cr, colour.title)
    local baseline = y + (style.bar + style.bevel) / 2 + style.title_size * 0.36
    cairo_move_to(cr, x + style.pad, baseline)
    cairo_show_text(cr, panel.title)

    -- The date follows on the same row, and any estimate is on the right. Both
    -- are drawn in a smaller size if they would not fit.
    local left = x + style.pad + text_width(cr, panel.title) + 16
    local right = x + w - style.pad
    local head, estimate = split_estimate(panel.head)
    local size = style.head_size
    set_font(cr, size)
    local needed = text_width(cr, head)
    local taken = estimate and text_width(cr, estimate) or 0
    local gap = estimate and 14 or 0
    local scale = math.min(1, (right - left - gap) / (needed + taken))
    set_font(cr, size * scale)
    set_colour(cr, colour.head)
    cairo_move_to(cr, left, baseline)
    cairo_show_text(cr, head)
    if estimate then
        cairo_move_to(cr, right - taken * scale, baseline)
        cairo_show_text(cr, estimate)
    end

    -- Duration bars end at the right-hand bevel. The longest task of all
    -- panels reaches halfway across.
    local right_edge = x + w - style.bevel
    for _, op in ipairs(panel.ops) do
        if op.hours then
            local length = (right_edge - x - w / 2) * op.hours / longest
            striped_bar(cr, right_edge - length, y + style.bar + op.y, length,
                style.duration, style.duration_stripe,
                colour.duration_dark, colour.duration_light)
        else
            set_font(cr, op.size)
            set_colour(cr, op.colour)
            cairo_move_to(cr, x + style.pad + op.x, y + style.bar + op.y)
            cairo_show_text(cr, op.text)
        end
    end
    cairo_new_path(cr)
end

-- Draw all panels, one above the other, scaled down if they are too tall.
local function draw(cr, width, height)
    -- Lay the panels out at a width of "width / scale", so that after scaling
    -- down to fit the height they still fill the whole window. Wrapping changes
    -- the height, so repeat until the scale settles.
    local scale, w, total = 1, 0, 0
    for _ = 1, 6 do
        w = width / scale - 2 * style.margin
        total = 2 * style.margin
        for i, panel in ipairs(panels) do
            local ops, body = layout(cr, panel.rows, w - 2 * style.pad,
                panel.bars)
            panel.ops = ops
            panel.height = style.bar + body + style.stripes
            total = total + panel.height + (i > 1 and style.gap or 0)
        end
        local new = math.min(1, height / total)
        if math.abs(new - scale) < 0.002 then break end
        scale = new
    end
    -- Rounding may leave the result slightly too tall.
    scale = math.min(scale, height / total)

    local longest = 0
    for _, panel in ipairs(panels) do
        for _, op in ipairs(panel.ops) do
            longest = math.max(longest, op.hours or 0)
        end
    end

    if scale < 1 then
        cairo_scale(cr, scale, scale)
    end

    local y = style.margin
    for _, panel in ipairs(panels) do
        draw_panel(cr, panel, style.margin, y, w, panel.height, longest)
        y = y + panel.height + style.gap
    end
end

function conky_tasks_draw()
    if conky_window == nil then return end
    load_panels()
    -- conky_surface() belongs to conky, so it is only destroyed if created
    -- here, which older versions of conky require.
    local surface = conky_surface and conky_surface()
    local own = not surface
    if own then
        surface = cairo_xlib_surface_create(conky_window.display,
            conky_window.drawable, conky_window.visual,
            conky_window.width, conky_window.height)
    end
    local cr = cairo_create(surface)
    draw(cr, conky_window.width, conky_window.height)
    cairo_destroy(cr)
    if own then cairo_surface_destroy(surface) end
end

-- For testing: write the panels to the image file named in TASKS_PNG.
function conky_tasks_png()
    load_panels()
    local width, height = 580, 1370
    local surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32,
        width, height)
    local cr = cairo_create(surface)
    draw(cr, width, height)
    cairo_surface_write_to_png(surface, os.getenv('TASKS_PNG'))
    cairo_destroy(cr)
    cairo_surface_destroy(surface)
    return ''
end
