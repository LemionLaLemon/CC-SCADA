-- Horrendously written globals because I wanted these to be shorter 

warn = function(str)
    local prevTermColor = term.getTextColor()
    term.setTextColor(colors.red)
    print(str);
    term.setTextColor(prevTermColor)
end