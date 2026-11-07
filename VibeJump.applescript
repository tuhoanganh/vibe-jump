on open location theURL
	try
		do shell script "\"$HOME/.local/bin/vibe-jump\" " & quoted form of theURL & " >> \"$HOME/Library/Logs/vibe-jump.log\" 2>&1 || true"
	end try
end open location

on run
	try
		do shell script "\"$HOME/.local/bin/vibe-jump\" --pick >> \"$HOME/Library/Logs/vibe-jump.log\" 2>&1 || true"
	end try
end run
