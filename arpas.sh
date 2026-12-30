#!/bin/busybox sh
# Tab size: 4
#################################################################################
# Description:	Script for LibreELEC to remove unnecessary audio and subtitles	#
#				from media files. Convert not supported audio codecs.			#
#				Rename files. Move metadata files. Clean nfo files.				#
# Date: [2026-12-26]															#
# Version: [2.3.0]																#
# Add:		Output saved size percent. Check rsync existence. Allow one dot in	#
# 			file name. FFmpeg debug.											#
# Change: 	Move kodi files to copy kodi files.									#
# Fix:		File names with special symbols. Do not follow directory links.		#
#			--skip option. Division by 0. Copy kodi files once.					#
#			Automatic audio/subtitle tranfer with --overwrite option.			#
#			Move kodi files only when nfo exist. Do not show warning on "und" 	#
#			audio language.														#
#################################################################################

# Function to handle empty variables and set defaults.
set_default_variables() {
	variable_type="$1"
	variable_name="$2"
	default_value="$3"
	case "$variable_type" in
		"constant string")
			if eval "[ -z \"\${$variable_name}\" ]"; then
				if $VERBOSE_FLAG && ! $HELP_FLAG
				then printf '%s is not set, setting to default value: %s\n' "$variable_name" "$default_value"
				fi
				eval "readonly $variable_name='$default_value'"
			fi
			;;
		"variable string")
			if eval "[ -z \"\${$variable_name}\" ]"; then
				if $VERBOSE_FLAG && ! $HELP_FLAG
				then printf '%s is not set, setting to default value: %s\n' "$variable_name" "$default_value"
				fi
				eval "$variable_name='$default_value'"
			fi
			;;
		integer)
			if ! eval "printf '%s' \"\$$variable_name\"" | grep -qE '^[0-9]+$'; then
				if $VERBOSE_FLAG && ! $HELP_FLAG
				then printf '%s is not an number, setting to default value: %s\n' "$variable_name" "$default_value"
				fi
				eval "$variable_name='$default_value'"
			fi
			;;
		boolean)
			if ! eval "printf '%s' \"\$$variable_name\"" | grep -qE '^(true|false)$'; then
				if $VERBOSE_FLAG && ! $HELP_FLAG
				then printf '%s is not a boolean (true/false), setting to default value: %s\n' "$variable_name" "$default_value"
				fi
				eval "$variable_name='$default_value'"
			fi
			;;
		"numerical list")
			if eval "[ -n \"\${$variable_name}\" ]"; then
				if ! eval "printf '%s' \"\$$variable_name\"" | grep -qE '^[0-9]+([, ]+[0-9]+)*$'; then
					if $VERBOSE_FLAG && ! $HELP_FLAG
					then printf '%s does not contain a valid numerical list (numbers separated by commas or spaces), setting it to empty.\n' "$variable_name"
					fi
					eval "$variable_name=\"\""
				fi
			fi
			;;
	esac
}

# Function to store and output to screen error messages.
error() {
	errors="$errors$1\n"
	# Print when second parameter not given.
	[ -z "$2" ] && printf '\e[38;5;196m⚠️ %b\e[0m\n' "$1"
}

# Function to ensure last character of string.
confirm_last_character() {
	last_character=$(printf '%s' "$1" | tail -c 1)
	if [ "$last_character" != "$2" ]
	then printf '%s%s' "$1" "$2"
	else printf '%s' "$1"
	fi
	unset last_character
}

# Function to convert bytes to human readable form.
human_readable_size(){
	SIZE="$1" # input size in bytes
	UNITS="B KB MB GB TB PB" # list of unit prefixes.

	# Iterate through the units, starting from the smallest and working our way up.
	for UNIT in $UNITS; do
		test "${SIZE%.*}" -lt 1000 && break;

		# Divide the size by 1000 to get a new value for the next unit.
		SIZE=$(awk "BEGIN {printf \"%.2f\",${SIZE}/1000}")
	done

	# if the unit is still "B" at this point, it means we've already converted the size to bytes.
	# In that case, just print the size.
	if [ "$UNIT" = "B" ]
	then printf '%.f%s' "$SIZE" "$UNIT"
	else printf '%.2f%s' "$SIZE" "$UNIT"
	fi
	unset SIZE UNIT UNITS
}

# Main function to rename file, remove video, audio, subtitles and convert unsupported audio tracks.
convert_file(){
	source="$1" # Source /path/folder/file.extension 
	destination="$2" # Destination /path/ or /path/folder/file.extension in future will be /path/folder/file.extension

	# Extract the parent directory of the source path.
	source_directory=$(dirname "$source") # /path/folder
	source_folder="${source_directory##*/}" # folder
	source_directory="$source_directory/" # /path/folder/

	source_size=$(stat "$source" | grep "Size:" | awk '{print $2}')
	printf 'Source file: (%s) %s\n' "$source" "$(human_readable_size "$source_size")"

	# FFprobe command to extract video, audio and subtitles information.
	if file_streams="$(ffprobe -v error -print_format json -show_entries stream=index,codec_type,codec_name:stream_tags=language,title "$source")"
	then file_streams=$(printf '%s' "$file_streams" | jq -r '[.streams[]|{index: .index, codec_name: .codec_name, codec_type: .codec_type, language: .tags.language, title: .tags.title}]')
	else
		error "Extracting stream information from $source." "do not print"
		return 1
	fi

	# Output source file information.
	json_query_command='(["ID:","CODEC:","TYPE:","LANGUAGE:","TITLE:"]), (.[] | [.index, .codec_name, .codec_type, .language, .title]) | @tsv'
	printf '%s\n' "$file_streams" | jq -r "$json_query_command" | awk -F '\t' '{printf "%-3s %-17s %-9s %-9s %-0s\n", $1, $2, $3, $4, $5}'
	unset json_query_command

	# Remove video titles to file_streams.
	file_streams=$(printf '%s' "$file_streams" | jq '.[] |= if .codec_type == "video" then .title = null else . end')

	# Get video streams codecs.
	video_codecs=$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "video" and .codec_name != "mjpeg" and .codec_name != "jpeg" and .codec_name != "png") | .codec_name')

	# Check if any video codec is supported.
	video_codec_supported=false
	for video_codec in $video_codecs; do
		# Check if the codec is in the SUPPORTED_VIDEO_CODECS array.
		for supported_video_codec in $SUPPORTED_VIDEO_CODECS; do
			if [ "$supported_video_codec" = "$video_codec" ]; then
				video_codec_supported=true
				break 2 # Breaks out of both the inner and outer loops.
			fi
		done
	done
	unset video_codec supported_video_codec

	source_file_name=$(basename "$source") # file.ext
	source_file_name="${source_file_name%.*}" # file

	# Clean symbols in source_file_name.
	#renamed_file_name=$(printf '%s' "$source_file_name" | sed 's/[/&\*]/\\&/g') # Puts a backslash in front of every []\/&^$* 
	renamed_file_name=$(printf '%s' "$source_file_name" | sed 's/\.\./tas_hkas/g') # Replace .. to tas_hkas
	# If only one dot found then not remove.
	dots_count=$(printf '%s' "$renamed_file_name" | tr -cd '.' | wc -c)
	if [ "$dots_count" -gt 1 ]
	then renamed_file_name=$(printf '%s' "$renamed_file_name" | tr '.' ' ')	# Replace all . to space
	fi
	unset dots_count
	renamed_file_name=$(printf '%s' "$renamed_file_name" | sed 's/tas_hkas/./g') # Replace tas_hkas to .
	renamed_file_name=$(printf '%s' "$renamed_file_name" | tr '_' ' ')	# Replace all _ to space
	renamed_file_name=$(printf '%s' "$renamed_file_name" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//') # Remove both leading and trailing spaces.
	renamed_file_name=$(printf '%s' "$renamed_file_name" | sed 's/ \+/ /g' ) # Substitute multiple spaces with a single space.
	renamed_file_name=$(printf '%s' "$renamed_file_name" | sed 's#\(.*\) /#\1/#') # Replace last " /" to "/" for TV series directory creation.

	destination_path="$destination" # Destination /path/ or /path/folder/file.extension
	destination_folder="${destination_path%/*}" # /path or /path/folder/file
	destination_folder="${destination_folder##*/}" # path or folder

	# Make destination path from destination path and source file name.
	source_extension=$(printf '%s' "$source" | awk -F. '{print $NF}')
	if $video_codec_supported && [ "$source_extension" != "mka" ]
		then destination_extension="mkv"
		else destination_extension="$source_extension"
	fi

	# Regular expression to match various TV series patterns.
	series_pattern=$(printf '%s' "$renamed_file_name" | grep -Eo "([Ss])([0-9]+)[._ -]?([Ee])([0-9]+)")

	if [ -n "$series_pattern" ]; then
		for pattern in $series_pattern; do
			# If TV series pattern found, normalize it to the "S01E01" format.
			season=$(printf '%s' "$pattern" | sed -E 's/[^0-9]*([0-9]+)[^0-9]+([0-9]+)/\1/')
			episode=$(printf '%s' "$pattern" | sed -E 's/[^0-9]*([0-9]+)[^0-9]+([0-9]+)/\2/')
			# Remove leading zeros from season and episode variables.
			season=$(printf '%s' "$season" | sed 's/^0*//')
			episode=$(printf '%s' "$episode" | sed 's/^0*//')
			normalized_series="$(printf '%s' "$normalized_series")S$(printf '%02d' "$season")E$(printf '%02d' "$episode")"
		done
		unset pattern season episode

		# Add subfolder for TV series if destination folder not same as source folder.
		if [ "$destination_folder" != "$source_folder" ]
		then destination_path="$destination_path$source_folder/"
		fi

		# Check if $renamed_file_name starts with the series pattern.
		if printf '%s' "$renamed_file_name" | grep -q "^$series_pattern" > /dev/null; then
			# Replace series patern to normalized series of renamed file.
			destination=$(printf '%s' "$renamed_file_name" | sed "s/$series_pattern/$normalized_series/g")
		else
			# Trim everything after TV series pattern.
			destination=$(printf '%s' "$renamed_file_name" | sed "s/$series_pattern.*//")
			destination="$destination$normalized_series"
		fi
		unset renamed_file_name normalized_series series_pattern
	else
		# If no TV series pattern found, keep the original string and search movie pattern.
		# If destination starts with DEFAULT_TV_SHOWS_DESTINATION change it to DEFAULT_MOVIE_DESTINATION.
		if [ -n "$DEFAULT_TV_SHOWS_DESTINATION" ] && printf '%s' "$destination_path" | grep -q "^$DEFAULT_TV_SHOWS_DESTINATION"
		then destination_path="$DEFAULT_MOVIE_DESTINATION${destination_path#"$DEFAULT_TV_SHOWS_DESTINATION"}"
		fi

		[ -z "$current_year" ] && current_year=$(date +%Y)

		# Extract all four-digit numbers from the renamed_file_name and filter out the between 1902 and current_year.
		for year in $(printf '%s' "$renamed_file_name" | grep -oE '[0-9]{4}'); do
			# First movie was released 1902.
			if [ "$year" -ge 1902 ] && [ "$year" -le "$current_year" ]
			then valid_year=$year
			fi
		done
		unset year

		# Check if the variable 'valid_year' is not empty.
		if [ -n "$valid_year" ]; then
			# Truncate the file name after the last occurrence of the year.
			# If the filename contains the year surrounded by double parentheses (e.g., "file((2023))").
			if printf '%s' "$renamed_file_name" | grep -q "(($valid_year))" > /dev/null
				then destination="${renamed_file_name%%(*}"
			# If the filename contains the year surrounded by parentheses (e.g., "file(2023)").
			elif printf '%s' "$renamed_file_name" | grep -q "($valid_year)" > /dev/null
				then destination="${renamed_file_name%%"($valid_year)"*}"
			else # If the filename contains the year without surrounding parentheses (e.g., "file2023").
				destination="${renamed_file_name%"$valid_year"*}"
			fi
			unset renamed_file_name

			# Check if the last character is " " in destination. If not, add " ".
			destination=$(confirm_last_character "$destination" " ")
			# Output in "destination (2023)" format.
			destination="$destination($valid_year)"
			unset valid_year
		else
			# If do not found years then fallback to source file name.
			destination="$source_file_name"
		fi

		# Rename parent movie folder if it same as file name.
		if [ "$source_folder" = "$source_file_name" ] || [ -f "${source%.*}.nfo" ] || [ -f "${source_directory}movie.nfo" ] || [ -f "${source_directory}tvshow.nfo" ]; then
			# Add folder if destination not same as source file name and destination.
			if [ "$source_file_name" != "$destination_folder" ]; then
				if [ "$destination_folder" != "$destination" ]; then
					if [ "$destination" = "$source_file_name" ] && $NO_VIDEO_FLAG
					then : # NOP
					else destination_path="$destination_path$destination/"
					fi
				fi
			fi
		fi
	fi

	# Rename destination_folder if it is same as source file name.
	if [ "$source_file_name" = "$destination_folder" ]; then
		destination_path="${destination_path%/*}" # /path/folder
		destination_path="${destination_path%/*}/$destination/"
		destination_folder="$destination"
	fi

	# Audio file save as .mka in source directory.
	if $NO_VIDEO_FLAG; then
		destination_extension="mka"
		if printf '%s' "$destination_path" | grep -q "^$DEFAULT_TV_SHOWS_DESTINATION" > /dev/null
			then destination="${source%.*}.$destination_extension"
		elif printf '%s' "$destination_path" | grep -q "^$DEFAULT_MOVIE_DESTINATION" > /dev/null
			then destination="${source%.*}.$destination_extension"
		else destination="$destination_path$destination.$destination_extension"
		fi
	else
		# Destination path + normalized file name + extension.
		destination="$destination_path$destination.$destination_extension"
	fi

	# Check if source and destination are the same.
	if [ "$source" -ef "$destination" ] && ! $TEST_FLAG; then
		error "Source and destination cannot be the same file (${source#"$source_directory"})."
		return 1
	fi

	# Select audio tracks from command line parameters.
	selected_audio_tracks_count=0
	if $AUDIO_FLAG && [ "$audio_track_user_choice" != "all" ]; then
		audio_tracks="$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "audio") | .index')"
		if [ -n "$audio_tracks" ]; then
			# Select only existing audio tracks from command line parameters.
			for audio_track in $audio_tracks; do
				for console_audio_track in $audio_track_user_choice; do
					if [ "$audio_track" -eq "$console_audio_track" ]; then
						if [ -n "$selected_audio_tracks" ]
						then selected_audio_tracks="$selected_audio_tracks $audio_track"
						else selected_audio_tracks="$audio_track"
						fi
					fi
				done
			done
			if [ -z "$selected_audio_tracks" ]; then 
				audio_track_user_choice_count=$(printf '%s' "$audio_track_user_choice" | grep -c '[^[:space:]]')
				if [ "$audio_track_user_choice_count" -gt 1 ]
				then warning="Can not select '$audio_track_user_choice' audio tracks in '$source' file"
				else warning="Can not select '$audio_track_user_choice' audio track in '$source' file"
				fi
				printf '\e[38;5;220m! Warning: %s.\e[0m\n' "$warning"
				warnings="$warnings$warning\n"
			fi
		else 
			warning="Do not found any audio tracks in '$source' file"
			printf '\e[38;5;220m! Warning: %s.\e[0m\n' "$warning"
			warnings="$warnings$warning\n"
		fi
		unset warning audio_track_user_choice_count audio_track audio_tracks console_audio_track

		# Select audio track from first not null language audio track.
		selected_audio_tracks_count=$(printf '%s' "$selected_audio_tracks" | grep -c '[^[:space:]]')
		for selected_audio_track in $selected_audio_tracks; do
			audio_language=$(printf '%s' "$file_streams" | jq -r --arg selected_audio_track "$selected_audio_track" '.[] | select(.index == ($selected_audio_track | tonumber) and .codec_type == "audio" and .language != null) | .language')
			if [ -n "$audio_language" ]
			then break
			fi
		done
	else # Automaticaly select audio tracks based on preferred and fallback languages.
		for language in $LANGUAGES; do
			audio_tracks="$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "audio" and .language == $lang) | .index')"
			if [ -n "$audio_tracks" ]; then
				selected_audio_tracks="$audio_tracks"
				unset audio_tracks

				# Prefer select professional audio tracks.
				selected_audio_tracks_count=$(printf '%s' "$selected_audio_tracks" | grep -c '[^[:space:]]')
				if [ "$selected_audio_tracks_count" -gt 1 ]; then
					# "i" makes the regex case-insensitive. Matches "prof", "Prof", "PROF", etc.
					profesional_audio_tracks="$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "audio" and .title != null and .language == $lang) | select((.title | test("prof|Проф"; "i")) or (.title | test("dub|дуб"; "i"))) | .index')"
					if [ -n "$profesional_audio_tracks" ]
					then selected_audio_tracks="$profesional_audio_tracks"
					fi
					unset profesional_audio_tracks
				fi
				audio_language=$language
				break
			fi
		done
		unset language

		# Fallback. Take all audio tracks.
		if [ -z "$selected_audio_tracks" ]; then
			selected_audio_tracks="$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "audio") | .index')"
		fi

		# If more than one selected audio track then ask user select tracks to keep.
		selected_audio_tracks_count=$(printf '%s' "$selected_audio_tracks" | grep -c '[^[:space:]]')
		if [ "$selected_audio_tracks_count" -gt 1 ] && [ "$audio_track_user_choice" != "all" ]; then
			# Check if -a parameter is given to script.
			if [ -z "$audio_track_user_choice" ]; then
				# Construct the jq command dynamically.
				for selected_audio_track in $selected_audio_tracks; do
				# Append audio index element to jq command.
					if [ -z "$json_query_command" ]
 					then json_query_command="$selected_audio_track"
					else json_query_command="$json_query_command,$selected_audio_track"
					fi
				done
				unset selected_audio_track

				# Output existing destination file information.
				printf '\n⚠️ Found %s audio tracks of %s\n' "$selected_audio_tracks_count" "$audio_language"
				json_query_command='(["ID:","LANGUAGE:","TITLE:"]), (.['"$json_query_command"'] | [.index, .language, .title]) | @tsv'
				printf '%s\n' "$file_streams" | jq -r "$json_query_command" | awk -F '\t' '{printf "%-3s %-9s %-0s\n", $1, $2, $3}'
				unset json_query_command

				# Read user input.
				echo "Write audio track ID that you want to keep, multiple ID's can be separated by spaces."
				printf "To select all tracks press ENTER:"
				read -r audio_track_user_choice
				# tr -d '[:punct:]'` to remove any punctuation from the input, ensuring that it doesn't contain special characters.
				# !"#$%&'()*+,-./:;<=>?@[\]^_`{|}~
				audio_track_user_choice=$(printf '%s' "$audio_track_user_choice" | tr -d '[:punct:]')
			fi

			# Split the user input in words and check each one.
			for user_audio_track in $audio_track_user_choice; do
				if printf '%s' "$user_audio_track" | grep -q '^[0-9]' > /dev/null; then
					for selected_audio_track in $selected_audio_tracks; do
						if [ "$user_audio_track" -eq "$selected_audio_track" ]; then
							if [ -n "$user_selected_audio_tracks" ]
							then user_selected_audio_tracks="$user_selected_audio_tracks $user_audio_track"
							else user_selected_audio_tracks="$user_audio_track"
							fi
						fi
					done
				fi
			done
			unset user_audio_track selected_audio_track

			# Change selected audio track to user selected audio tracks.
			if [ -n "$user_selected_audio_tracks" ]; then
				selected_audio_tracks="$user_selected_audio_tracks"
				unset user_selected_audio_tracks
			fi

			# Reset audio track choice if not set as script argument.
			unset audio_track_user_choice
		# ${LANGUAGES%% *} # The result is the first word of $LANGUAGES.
		elif [ "$audio_language" != "${LANGUAGES%% *}" ] && [ -n "$audio_language" ]; then
			warning="Selected audio language '$audio_language' is not your first '${LANGUAGES%% *}' language"
			warnings="$warnings$warning in file \"$source\"\n"
			printf '\e[38;5;220m! Warning: %s.\e[0m\n' "$warning"
			unset warning
		fi
	fi

	# Output existing destination file information.
	if [ -f "$destination" ]; then
		if destination_file_streams="$(ffprobe -v error -print_format json -show_entries stream=index,codec_type,codec_name:stream_tags=language,title "$destination")";then
			destination_file_streams=$(printf '%s' "$destination_file_streams" | jq -r '[.streams[]|{index: .index, codec_name: .codec_name, codec_type: .codec_type, language: .tags.language, title: .tags.title}]')
			destination_size=$(stat "$destination" | grep "Size:" | awk '{print $2}')
			printf '\nExisting destination file: (%s) %s\n' "$destination" "$(human_readable_size "$destination_size")"
			json_query_command='[ "ID:", "CODEC:", "TYPE:", "LANGUAGE:", "TITLE:"], (.[] | {index: .index, codec_name: .codec_name, codec_type: .codec_type, language: .language, title: .title} | [.index, .codec_name, .codec_type, .language, .title]) | @tsv'
			printf '%s\n' "$destination_file_streams" | jq -r "$json_query_command" | awk -F '\t' '{printf "%-3s %-17s %-9s %-9s %-0s\n", $1, $2, $3, $4, $5}'
			unset destination_size json_query_command
		fi
	fi

	# Transfer audio title from egzisting destination file. Only when selected and destination audio tracks is only one, and source does not have audio title, and destination has.
	if [ -n "$destination_file_streams" ] && [ "$selected_audio_tracks_count" -eq 1 ]; then
		source_audio_title="$(printf '%s' "$file_streams" | jq -r --arg lang "$audio_language" '.[] | select(.codec_type == "audio" and .language == $lang and .title != null) | .title')"
		destination_audio_titles="$(printf '%s' "$destination_file_streams" | jq -r --arg lang "$audio_language" '.[] | select(.codec_type == "audio" and .language == $lang and .title != null) | .title')"
		destination_audio_titles_count=$(printf '%s' "$destination_audio_titles" | grep -c '[^[:space:]]')
		if [ -z "$source_audio_title" ] && [ "$destination_audio_titles_count" -eq 1 ]; then
			if $OVERWRITE_FLAG;then # Transfer automaticaly.
				$VERBOSE_FLAG && printf 'Source audio track %s does not have title. Changing it to "%s"\n' "$selected_audio_tracks" "$destination_audio_titles"
				source_audio_index="$selected_audio_tracks"
				destination_audio_title="$destination_audio_titles"
				# Transfer audio title to file_streams.
				file_streams=$(printf '%s' "$file_streams" | jq --arg index "$source_audio_index" --arg title "$destination_audio_title" '.[] |= if .index == ($index | tonumber) then .title = $title else . end')
			else # Ask user.
				printf 'Source audio track %s does not have title. Overwrite it with "%s"? [y/N] ' "$selected_audio_tracks" "$destination_audio_titles"
				read -r transfer_audio_title_user_choice
				case "$transfer_audio_title_user_choice" in
					y|Y)
						# Transfer audio title to file_streams.
						file_streams=$(printf '%s' "$file_streams" | jq --arg index "$selected_audio_tracks" --arg title "$destination_audio_titles" '.[] |= if .index == ($index | tonumber) then .title = $title else . end')
						;;
				esac
				unset transfer_audio_title_user_choice
			fi
		fi
	fi
	unset selected_audio_tracks_count source_audio_title destination_audio_titles destination_audio_titles_count

	# Select all audio tracks if not found preferred and fallback tracks.
	if ! $AUDIO_FLAG; then 
		if [ -z "$selected_audio_tracks" ]; then
			selected_audio_tracks="$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "audio") | .index')"
		else
			# Or add commentary audio.
			commentary_audio_title="$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "audio" and .title != null) | select(.title | test("Commentary"; "i"))')"
			if [ -n "$commentary_audio_title" ]; then
				# Select commentary audio by languages.
				for language in $LANGUAGES; do
					if [ "$language" = "$audio_language" ]
					then continue # Do not include same commentary language as audio language.
					fi
					commentary_audio_track=$(printf '%s' "$commentary_audio_title" | jq -r --arg lang "$language" '. | select(.language == $lang) | .index')
					if [ -n "$commentary_audio_track" ]; then
						if [ -n "$selected_audio_tracks" ]
						then selected_audio_tracks="$selected_audio_tracks $commentary_audio_track"
						else selected_audio_tracks="$commentary_audio_track"
						fi
						break # Do not add fall back languages.
					fi
				done
			fi
			unset language commentary_audio_title commentary_audio_track
		fi
	fi

	# Select subtitles.
	subtitle_tracks_count=0
	for language in $LANGUAGES; do
		subtitle_tracks=$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "subtitle" and .language == $lang) | .index')
		if [ -n "$subtitle_tracks" ]; then
			subtitle_language="$language"
			subtitle_tracks_count=$(printf '%s' "$subtitle_tracks" | grep -c '[^[:space:]]')
			# Prefer select professional subtitles.
			if [ "$subtitle_tracks_count" -gt 1 ]; then
				# "i" makes the regex case-insensitive. Matches "prof", "Prof", "PROF", etc.
				profesional_subtitle_tracks="$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "subtitle" and .title != null and .language == $lang) | select(.title | test("prof|Проф"; "i")) | .index')"
				if [ -n "$profesional_subtitle_tracks" ]; then
					subtitle_tracks="$profesional_subtitle_tracks"
					subtitle_tracks_count=$(printf '%s' "$subtitle_tracks" | grep -c '[^[:space:]]')
					if [ "$subtitle_tracks_count" -gt 1 ]; then
						# Prefer select subrip over hdmv_pgs_subtitle for professional subtitles.
						profesional_subtitle_tracks="$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "subtitle" and .title != null and .language == $lang and .codec_name == "subrip") | select(.title | test("prof|Проф"; "i")) | .index')"
							if [ -n "$profesional_subtitle_tracks" ]; then
								subtitle_tracks="$profesional_subtitle_tracks"
								subtitle_tracks_count=$(printf '%s' "$subtitle_tracks" | grep -c '[^[:space:]]')
							fi
					fi
				else
					# Prefer select subrip over hdmv_pgs_subtitle for not professional subtitles.
					subrip_subtitle_tracks=$(printf '%s' "$file_streams" | jq -r --arg lang "$language" '.[] | select(.codec_type == "subtitle" and .language == $lang and .codec_name == "subrip") | .index')
					if [ -n "$subrip_subtitle_tracks" ]
					then subtitle_tracks="$subrip_subtitle_tracks"
					fi
				fi
			fi
			break # Do not include fallback languages.
		fi

		# Do not include fall back languages.
		if [ "$audio_language" = "$language" ]
		then break
		fi
	done
	unset profesional_subtitle_tracks subrip_subtitle_tracks

	# Import subtitle track title from existing file.
	if [ -n "$destination_file_streams" ] && [ "$subtitle_tracks_count" -eq 1 ]; then
		# Count existing destination subtitles count.
		destination_subtitle_titles="$(printf '%s' "$destination_file_streams" | jq -r --arg lang "$subtitle_language" '.[] | select(.codec_type == "subtitle" and .language == $lang and .title != null) | .title')"
		destination_subtitle_titles_count=$(printf '%s' "$destination_subtitle_titles" | grep -c '[^[:space:]]')
		source_subtitle_title="$(printf '%s' "$file_streams" | jq -r --arg lang "$subtitle_language" '.[] | select(.codec_type == "subtitle" and .language == $lang and .title != null) | .title')"
		if [ -z "$source_subtitle_title" ] && [ "$destination_subtitle_titles_count" -eq 1 ]; then
			if $OVERWRITE_FLAG;then # Transfer automaticaly.
				destination_subtitle_title="$destination_subtitle_titles"
				$VERBOSE_FLAG && printf 'Source subtitle track %s does not have title. Changing it to "%s"\n' "$subtitle_tracks" "$destination_subtitle_title"
				source_subtitle_index="$subtitle_tracks"
				# Transfer subttle title to file_streams.
				file_streams=$(printf '%s' "$file_streams" | jq --arg index "$source_subtitle_index" --arg title "$destination_subtitle_title" '.[] |= if .index == ($index | tonumber) then .title = $title else . end')
			else # Ask user.
				printf 'Source subtitle track %s does not have title. Overwrite it with "%s"? [y/N] ' "$subtitle_tracks" "$destination_subtitle_title"
				read -r transfer_subtitle_title_user_choice
				case "$transfer_subtitle_title_user_choice" in
					y|Y)
						source_subtitle_index="$subtitle_tracks"
						destination_subtitle_title="$destination_subtitle_titles"
						# Transfer subttle title to file_streams.
						file_streams=$(printf '%s' "$file_streams" | jq --arg index "$source_subtitle_index" --arg title "$destination_subtitle_title" '.[] |= if .index == ($index | tonumber) then .title = $title else . end')
						;;
					*)
						unset source_subtitle_index destination_subtitles_title
						;;
				esac
				unset transfer_subtitle_title_user_choice
			fi
		fi
	fi
	unset destination_file_streams source_subtitle_title destination_subtitle_titles subtitle_tracks_count destination_subtitle_titles_count

	# Select commentary subtitles.
	commentary_subtitle=$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "subtitle" and .title != null) | select(.title | contains("Commentary"))')
	if [ -n "$commentary_subtitle" ]; then
		# Select commentary subtitles by languages.
		for language in $LANGUAGES; do
			if [ "$language" != "$subtitle_language" ]; then
				commentary_subtitle_tracks=$(printf '%s' "$commentary_subtitle" | jq -r --arg lang "$language" '. | select(.language == $lang) | .index')
				if [ -n "$commentary_subtitle_tracks" ]; then
					if [ -n "$subtitle_tracks" ]
					then subtitle_tracks="$subtitle_tracks $commentary_subtitle_tracks"
					else subtitle_tracks="$commentary_subtitle_tracks"
					fi
					break # Adds one language commentary subtitles.
				fi
			fi
		done
		unset language commentary_subtitle commentary_subtitle_tracks
	fi

	# If not found preferred audio and subtitles languages then take all subtitles.
	if [ -z "$audio_language" ] && [ -z "$subtitle_language" ]
	then subtitle_tracks=$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "subtitle") | .index')
	fi
	unset audio_language subtitle_language

	# Create FFmpeg command.
	set -- ffmpeg -hide_banner -xerror 
	if $FFMPEG_DEBUG_FLAG
	then set "$@" -loglevel debug
	else set "$@" -loglevel warning
	fi
	set "$@" -stats -analyzeduration 2147483647 -probesize 2147483647 -i "$source"

	if $NO_VIDEO_FLAG; then
		# Do not output video.
		set "$@" -vn
	elif [ -n "$video_codecs" ]; then
		# Add video and remove title.
		selected_video_tracks="$(printf '%s' "$file_streams" | jq -r '.[] | select(.codec_type == "video" and .codec_name != "mjpeg" and .codec_name != "jpeg" and .codec_name != "png") | .index')"
		destination_video_track_index=0
		for selected_video_track in $selected_video_tracks; do
			set "$@" -map 0:"$selected_video_track" -c:V:"$destination_video_track_index" copy -metadata:s:v:"$destination_video_track_index" title=""
			destination_video_track_index=$(( destination_video_track_index + 1 ))
		done
		unset destination_video_track_index selected_video_track
	fi

	# Map audio tracks.
	for audio_track in $selected_audio_tracks
	do set "$@" -map 0:"$audio_track"
	done

	# Add audio tracks.
	skipable_file=true # does destination same as source?
	destination_audio_track_index=0
	for audio_track in $selected_audio_tracks; do
		audio_codec="$(printf '%s' "$file_streams" | jq -r --arg audio_track "$audio_track" '.[$audio_track|tonumber].codec_name')"

		# Check if a audio codec is supported.
		audio_codec_supported=false
		for supported_codec in $SUPPORTED_AUDIO_CODECS; do
			if [ "$audio_codec" = "$supported_codec" ]; then
				audio_codec_supported=true
				break
			fi
		done
		unset supported_codec

		# Decide convert or copy audio track.
		if $video_codec_supported || [ -z "$video_codecs" ] || $NO_VIDEO_FLAG; then
			if $audio_codec_supported
			then set "$@" -c:a:"$destination_audio_track_index" copy
			else
				set "$@" -c:a:$destination_audio_track_index "$CONVERT_AUDIO_CODEC"
				skipable_file=false
				# Change codec name for destination screen output.
				file_streams=$(printf '%s' "$file_streams" | jq --arg index "$audio_track" --arg codec_name "$CONVERT_AUDIO_CODEC" '.[] |= if .index == ($index | tonumber) then .codec_name = $codec_name else . end')
			fi
		else set "$@" -c:a:"$destination_audio_track_index" copy
		fi

		# Change audio title from existing destination file.
		if [ -n "$source_audio_index" ] && [ "$source_audio_index" -eq "$audio_track" ] && [ -n "$destination_audio_title" ]
		then set "$@" -metadata:s:a:"$destination_audio_track_index" title="$destination_audio_title"
		fi

		destination_audio_track_index=$(( destination_audio_track_index + 1 ))
	done
	unset audio_track audio_codec destination_audio_track_index video_codecs video_codec_supported source_audio_index destination_audio_title

	# Add subtitles to FFmpeg command.
	if [ -n "$subtitle_tracks" ]; then
		destination_subtitle_track_index=0
		for subtitle_track in $subtitle_tracks; do
			set "$@" -map 0:"$subtitle_track"
			# Change subtitle title from existing destination file.
			if [ -n "$source_subtitle_index" ] && [ "$source_subtitle_index" -eq "$subtitle_track" ] && [ -n "$destination_subtitle_title" ]
			then set "$@" -metadata:s:s:"$destination_subtitle_track_index" title="$destination_subtitle_title"
			fi
			destination_subtitle_track_index=$(( destination_subtitle_track_index + 1 ))
		done
		# Do not convert subtitles.
		set "$@" -c:s copy
		unset subtitle_track destination_subtitle_track_index destination_subtitles_title
	fi

	selected_destination_tracks="$selected_video_tracks $selected_audio_tracks $subtitle_tracks"
	unset selected_video_tracks selected_audio_tracks subtitle_tracks

	# Output destination file information.
	# Construct the destination file output jq command.
	for selected_destination_track in $selected_destination_tracks; do
	# Append selected indexes to jq command.
		if [ -n "$json_query_command" ]
		then json_query_command="$json_query_command,$selected_destination_track"
		else json_query_command="$selected_destination_track"
		fi
	done
	unset selected_destination_track

	json_query_command='[ "ID:", "CODEC:", "TYPE:", "LANGUAGE:", "TITLE:"], (.['"${json_query_command}] | {index: .index, codec_name: .codec_name, codec_type: .codec_type, language: .language, title: .title} | [.index, .codec_name, .codec_type, .language, .title]) | @tsv"
	printf '\nDestination file: (%s)\n' "$destination"
	printf '%s\n' "$file_streams" | jq -r "$json_query_command" | awk -F '\t' '{printf "%-3s %-17s %-9s %-9s %-0s\n", $1, $2, $3, $4, $5}'
	unset json_query_command

	# Skip files with warning.
	source_streams_count=$(printf '%s' "$file_streams" | jq -r '.[] | .index'| grep -c "")
	unset file_streams
	destination_streams_count=0
	for selected_destination_track in $selected_destination_tracks
	do destination_streams_count=$((destination_streams_count + 1))
	done
	unset selected_destination_track
	if $SKIP_FLAG && [ "$source_streams_count" -eq "$destination_streams_count" ] && $skipable_file
	then
		warning="Skipping file $source"
		warnings="$warnings$warning\n"
		printf '\e[38;5;220m! Warning: %s.\e[0m\n' "$warning"
		unset warning skipable_file source_streams_count destination_streams_count selected_destination_tracks
		return 0
	fi
	unset skipable_file source_streams_count destination_streams_count

	# Do not prompt ffmpeg to overwrite existing files.
	if $OVERWRITE_FLAG || [ "$transfer_audio_title_user_choice" = "y" ] || [ "$transfer_audio_title_user_choice" = "Y" ]; then
		set "$@" -y
		ffmpeg_file_overwrite_error=false
		unset transfer_audio_title_user_choice
	# Do not overwrite existing files when skipping files.
	elif [ -f "$destination" ] && $SKIP_FLAG; then
		set "$@" -n
		ffmpeg_file_overwrite_error=true
	# Overide ffmpeg interactive file overwrite prompt, because it not return error when select "N".
	elif [ -f "$destination" ] && ! $TEST_FLAG; then
		printf '\nFile "%s" already exists. Overwrite? [y/N]' "$destination"
		read -r file_overwrite_user_choice
		case "$file_overwrite_user_choice" in
			y|Y)
				set "$@" -y
				ffmpeg_file_overwrite_error=false
				;;
			*)
				set "$@" -n
				ffmpeg_file_overwrite_error=true
				;;
		esac
		unset file_overwrite_user_choice
	else ffmpeg_file_overwrite_error=false
	fi
	
	set "$@" "$destination"
	# print ffmpeg command before execution.
	for ffmpeg_argument in "$@"; do

		if [ "$ffmpeg_argument" = "$source" ] || [ "$ffmpeg_argument" = "$destination" ]
			then ffmpeg_argument="\"$ffmpeg_argument\""
		elif [ "$ffmpeg_argument" = "title=" ]
			then ffmpeg_argument="title=\"\""
		fi

		if [ -z "$printable_ffmpeg_command" ]
		then printable_ffmpeg_command="$ffmpeg_argument"
		else printable_ffmpeg_command="$printable_ffmpeg_command $ffmpeg_argument"
		fi
	done
	printf '\n%s\n' "$printable_ffmpeg_command"

	# Create not existing destination directory.
	if ! $TEST_FLAG && ! $ffmpeg_file_overwrite_error; then
		if [ ! -d "$(dirname "$destination")" ]; then
			# Create directory and check for errors.
			if ! mkdir -p "$(dirname "$destination")"; then
				error "FFmpeg cannot create file in not existing directory. Skipping (${source#"$source_directory"}) file."
				return 1
			fi
		fi

		# Record the FFmpeg start time also for dry run.
		ffmpeg_start_time=$(date +%s)
		# Run FFmpeg command and check FFmpeg errors.
		if ! $ffmpeg_file_overwrite_error && "$@";then
			# Successful FFmpeg end time.
			ffmpeg_end_time=$(date +%s)

			# Calculate the difference in seconds.
			ffmpeg_run_time=$((ffmpeg_end_time - ffmpeg_start_time))
			# Format the execution time using date command.
			formatted_time=$(date -u -d @"$ffmpeg_run_time" +"%T")
			# Output time in format hours:minutes:seconds how long took function and how long took whole script to finish.

			# Compare source and destination files after conversation.
			if [ -f "$destination" ]
			then destination_size=$(stat "$destination" | grep "Size:" | awk '{print $2}')
			else destination_size=0
			fi

			# Check if the destination file is bigger than the source file.
			if [ "$destination_size" -gt "$source_size" ]; then
				error "Destination file (${destination#"$input_destination"}) is bigger than source file (${source#"$source_directory"})."
				return 1
			fi

			# Check if the destination file is less than 10% of the source file size.
			if [ "$destination_size" -eq 0 ] || [ "$destination_size" -lt $((source_size / 10)) ] && ! $NO_VIDEO_FLAG; then
				error "Destination file (${destination#"$input_destination"}) is less than 10%% of the source file. Deleting it."

				# Delete destination file.
				if [ -f "$destination" ]
				then rm "$destination"
				fi
				return 1
			fi

			# Make destination file modification date same as source.
			if [ -f "$destination" ]
			then touch -r "$source" "$destination"
			else
				error "Destination file (${destination#"$input_destination"}) does not exist."
				return 1
			fi
		else
			# Record the failed FFmpeg end time.
			ffmpeg_end_time=$(date +%s)
			ffmpeg_run_time=$((ffmpeg_end_time - ffmpeg_start_time))
			if $ffmpeg_file_overwrite_error
			then error "Skipping. File '$destination' already exists." "do not print"
			else error "$printable_ffmpeg_command" "do not print"
			fi
			return 1
		fi

		# Move kodi files.
		if ! $NO_VIDEO_FLAG; then
			for source_nfo_file in .nfo movie.nfo tvshow.nfo;do
				# Create source and destination nfo file path.
				if [ "$source_nfo_file" = ".nfo" ]; then
					destination_nfo_file="${destination%.*}$source_nfo_file"
					source_nfo_file="${source%.*}$source_nfo_file"
				elif [ "$source_directory" != "$previous_source_directory" ]; then
					destination_nfo_file="$destination_path$source_nfo_file"
					source_nfo_file="$source_directory$source_nfo_file"
				else break
				fi

				echo
				# Clean source nfo file.
				if [ -f "$source_nfo_file" ]; then
					if $XMLSTARLET_EXIST_FLAG; then
						[ -L  "$destination_nfo_file" ] && rm "$destination_nfo_file"
						if xmlstarlet ed \
						-d '//*[not(node())]' \
						-d '//videoassettitle' \
						-d '//videoassetid' \
						-d '//videoassettype' \
						-d '//hasvideoversions' \
						-d '//hasvideoextras' \
						-d '//isdefaultvideoversion' \
						-d '//resume' \
						-d '//userrating' \
						-d '//watched' \
						-d '//playcount' \
						-d '//lastplayed' \
						-d '//ratings/rating[@name="NFO"]' \
						-d '//top250[text()="0"]' \
						-d '//runtime[text()="0"]' \
						-d '//isuserfavorite[text()="false"]' \
						-d '//outline[contains(//plot/text(), .)]' \
						-d '//fileinfo' \
						-d '//source[text()="UNKNOWN"]' \
						-d '//edition[text()="NONE"]' \
						-d '//mpaa[text()="Not Rated"]' \
						-d '//certification[text()="Not Rated"]' \
						-d '//mpaa[text()="NR"]' \
						-d '//certification[text()="NR"]' \
						-d '//original_filename' \
						-d '//user_note' \
						"$source_nfo_file" > "$destination_nfo_file"; then
							printf 'Clean %s\n' "$destination_nfo_file"
							# printf  'rm "%s"\n"$source_nfo_file"
							# if [ -f "$destination_nfo_file" ]
							# then rm "$source_nfo_file"
							# fi
						else
							set -- cp -f "$source_nfo_file" "$destination_nfo_file"
							if ! error="$("$@")"; then 
								error "$error copying \"$source_nfo_file\" file to \"$destination_nfo_file\""
								unset error
							fi
						fi
						### 📌 **Explanation of Commands**
						# Here’s what each `xmlstarlet ed -d` command does:
						# | `-d '//*[not(node())]'` | Remove **empty elements** (tags with no text and no children, like `<trailer/>` or `<empty></empty>`). |
						# | `-d '//ratings/rating[@name="NFO"]'` | Remove `<rating>` elements with `@name="NFO"`. |
						# | `-d '//top250[text()="0"]'` | Remove `<top250>` elements with value `0`. |
						# | `-d '//outline[contains(//plot/text(), .)]'` | Remove `<outline>` elements that are **substrings** of the `<plot>` text. |
						# | `-d '//fileinfo'` | Remove `<fileinfo>` elements. |
						# | `-d '//source[text()="UNKNOWN"]'` | Remove `<source>` elements with value `UNKNOWN`. |

					else error "xmlstarlet is not installed. Cannot clean $source_nfo_file"
					fi
				fi
			done
			unset destination_nfo_file
					
			# Copy all kodi files that names begin same as file name.
			if [ -n "$source_nfo_file" ];then
				# Copy kodi file with name that starts same as media file name.
				for kodi_file in "${source%.*}"*;do
					case "$kodi_file" in
						*.added|*.torrent)
							continue # Skip.
						;;
					esac
					if [ "$kodi_file" = "$source" ] || [ "$kodi_file" = "${source%.*}.nfo" ]
						then continue # Skip media and nfo files.
					elif [ -f "$kodi_file" ]; then
						# Extract the relative path and construct destination path.
						kodi_file_destination="${kodi_file#"${source%.*}"}"
						kodi_file_destination="${destination%.*}$kodi_file_destination"
						printf 'cp -f "%s" "%s"\n' "$kodi_file" "$kodi_file_destination"
						set -- cp -f "$kodi_file" "$kodi_file_destination"
						if ! error="$("$@")"
						then
							error "$error copying \"$kodi_file\" file."
						fi
					fi
				done
				unset kodi_file kodi_file_destination error

				# Copy kodi files that does not start same as file name.
				if [ "$previous_source_directory" != "$source_directory" ];then
					previous_source_directory="$source_directory"
					for kodi_file in "$source_directory"poster.* "$source_directory"movie.* "$source_directory"folder.* \
					"$source_directory"cover.* "$source_directory"fanart.* "$source_directory"backdrop.* \
					"$source_directory"banner.* "$source_directory"clearart.* "$source_directory"disc.* \
					"$source_directory"discart.* "$source_directory"thumb.* "$source_directory"landscape.* \
					"$source_directory"clearlogo.* "$source_directory"logo.* "$source_directory"keyart.* \
					"$source_directory"characterart.* "$source_directory"season.* "$source_directory"tvshow-trailers.* \
					"$source_directory"tvshow-trailer.*
					do
						if [ -f "$kodi_file" ]; then
							kodi_file_destination="$destination_path"$(basename "$kodi_file")
							printf 'cp -f "%s" "%s"\n' "$kodi_file" "$kodi_file_destination"
							set -- cp -f "$kodi_file" "$kodi_file_destination"
							if ! error="$("$@")"
							then 
								error "$error copying \"$kodi_file\" file."
								unset error
							fi
						fi
					done
					unset kodi_file kodi_file_destination error

					# Copy kodi folders with rsync.
					for kodi_folder in .actors/ trailers/ extrafanart/; do
						if [ -d "$source_directory$kodi_folder" ]; then
							if $RSYNC_EXIST_FLAG
							then
								printf 'rsync -av "%s%s" "%s%s"\n' "$source_directory" "$kodi_folder" "$destination_path" "$kodi_folder"
								set -- rsync -av "$source_directory$kodi_folder" "$destination_path$kodi_folder"
							else
								printf 'cp -r "%s%s" "%s%s"\n' "$source_directory" "$kodi_folder" "$destination_path" "$kodi_folder"
								set -- cp -r "$source_directory$kodi_folder" "$destination_path$kodi_folder"
							fi

							if ! error="$("$@")"
							then 
								error "$error copying \"$source_directory$kodi_folder\" folder."
								unset error
							#else rmdir "$source_directory$kodi_folder"
							fi
						fi
					done
					unset kodi_folder
				fi
			unset source_nfo_file
			fi
		fi

		# Calculate the difference in sizes.
		total_size=$((total_size + source_size))
		size_difference=$((source_size - destination_size))
		# Update the total saved bytes.
		total_size_difference=$((total_size_difference + size_difference))

		# Output saved disk size of every file.
		if [ "$size_difference" -gt 0 ]; then
			saved_size="Saved: $(human_readable_size "$size_difference") $(awk "BEGIN {printf \"%.f\",${size_difference}*100/$source_size}")% and it took $formatted_time to do so."
			printf '\e[92m%s\e[0m\n' "$saved_size"
		else
			error "${destination#"$input_destination"} is same size as source"
			return	1
		fi
		# Register all successful FFmpeg commands.
		messages_without_mistakes="$messages_without_mistakes$printable_ffmpeg_command\n$saved_size\n"
		unset saved_size source_size destination_size size_difference
	else
		# Register all successful fmmpeg commands.
		messages_without_mistakes="$messages_without_mistakes$printable_ffmpeg_command\n"
		# ffmpeg command execution time with error or dry run.
		ffmpeg_end_time=$(date +%s)
		ffmpeg_run_time=$((ffmpeg_end_time - ffmpeg_start_time))
	fi
}

# Function to check a file for errors.
check_file(){
	source="$1"
	source_directory=$(dirname "$source") # /path/folder

	# Output source file information.
	file_streams="$(ffprobe -v error -print_format json -show_entries stream=index,codec_type,codec_name:stream_tags=language,title "$source")"
	source_size=$(stat "$source" | grep "Size:" | awk '{print $2}')
	printf 'Source file: (%s) %s\n' "$source" "$(human_readable_size "$source_size")"
	unset source_size source_directory

	file_streams=$(printf '%s' "$file_streams" | jq -r '[.streams[]|{index: .index, codec_name: .codec_name, codec_type: .codec_type, language: .tags.language, title: .tags.title}]')
	json_query_command='(["ID:","CODEC:","TYPE:","LANGUAGE:","TITLE:"]), (.[] | [.index, .codec_name, .codec_type, .language, .title]) | @tsv'
	printf '%s\n' "$file_streams" | jq -r "$json_query_command" | awk -F '\t' '{printf "%-3s %-17s %-9s %-9s %-0s\n", $1, $2, $3, $4, $5}'
	unset file_streams json_query_command

	# Do not show ffmpeg status but catch all errors
	# eval ffmpeg -err_detect explode -v error -hide_banner -i \"$1\" -c copy -f null - 2>&1 >/dev/null
	# Run ffmpeg and capture its output and exit status
	# without video
	# ffmpeg_output=$(ffmpeg -v error -i "$1" -vn -f null - 2>&1)
	# ffmpeg_output=$(ffmpeg -v error -xerror -err_detect explode -i "$1" -f null - 2>&1)

	# Enable video decoding hardware accelleration.
	if [ -z "$hwaccel" ]; then
		hwaccels=$(ffmpeg -hide_banner -hwaccels)
		if printf '%s' "$hwaccels" | grep cuda > /dev/null
		then hwaccel=cuda
		elif printf '%s' "$hwaccels" | grep vaapi > /dev/null
		then hwaccel=vaapi
		fi
		unset hwaccels
	fi

	# Shows ffmpeg status but do not catch all errors.
	set -- ffmpeg -hide_banner -xerror -err_detect explode
	$FFMPEG_DEBUG_FLAG && set "$@" -loglevel debug
	[ -n "$hwaccel" ] && set "$@" -hwaccel "$hwaccel" -hwaccel_output_format "$hwaccel"
	set "$@" -analyzeduration 2147483647 -probesize 2147483647 -i "$source" -f null -
	
	# print ffmpeg command before execution.
	for ffmpeg_argument in "$@"; do
		if [ "$ffmpeg_argument" = "$source" ]
		then ffmpeg_argument="\"$ffmpeg_argument\""
		fi

		if [ -z "$printable_ffmpeg_command" ]
		then printable_ffmpeg_command="$ffmpeg_argument"
		else printable_ffmpeg_command="$printable_ffmpeg_command $ffmpeg_argument"
		fi
	done
	printf '\n%s\n' "$printable_ffmpeg_command"
	unset ffmpeg_argument printable_ffmpeg_command

	# Record the FFmpeg start time.
	ffmpeg_start_time=$(date +%s)

	if ! $TEST_FLAG; then
		#Run FFmpeg command and check FFmpeg errors.
		if ! "$@";then
			# Record the FFmpeg end time.
			ffmpeg_end_time=$(date +%s)
			ffmpeg_run_time=$((ffmpeg_end_time - ffmpeg_start_time))
			formatted_time=$(date -u -d @"$ffmpeg_run_time" +"%T")
			error "\"$source\". Check took $formatted_time"
			unset source ffmpeg_start_time ffmpeg_end_time ffmpeg_run_time formatted_time
			return 1
		else
			ffmpeg_end_time=$(date +%s)
			ffmpeg_run_time=$((ffmpeg_end_time - ffmpeg_start_time))
			formatted_time=$(date -u -d @"$ffmpeg_run_time" +"%T")

			printf '\e[92m✅ "%s". Check took %s to do so.\e[0m\n' "$source" "$formatted_time"
			messages_without_mistakes="$messages_without_mistakes$source\n"
		fi
	else
		# Dry run. Do nothing.
		messages_without_mistakes="$messages_without_mistakes$source\n"
		ffmpeg_end_time=$(date +%s)
		ffmpeg_run_time=$((ffmpeg_end_time - ffmpeg_start_time))
	fi
	unset source ffmpeg_start_time ffmpeg_end_time ffmpeg_run_time formatted_time
}

# Function to process files in a directory recursively.
process_directory() {
	source="$1"
	# Loop through files and sub folders in the folder.
	for path in "$source"*; do
		if [ -d "$path" ] && ! [ -L "$path" ]; then # Do not follow symlinks.
			#printf 'Searching media files in "%s" folder.\n' "$path"
			directories_count=$((directories_count + 1))
			# Recursively process sub folders.
			process_directory "$path/"
		elif [ -f "$path" ]; then
			files_count=$((files_count + 1))
			# Check if a file has a valid extension.
			file_extension=".${path##*.}"
			for extension in $EXTENSIONS; do
				if [ "$extension" = "$file_extension" ]; then

					# Change horizontal file separator lenght by terminal width.
					if [ -n "$terminal_width_command" ]
					then changed_terminal_width=$(eval "$terminal_width_command")
						if [ "$terminal_width" -ne "$changed_terminal_width" ]
						then
							terminal_width=$changed_terminal_width
							job_separator=$(printf '%*s' "$changed_terminal_width" " " | tr ' ' '-')
						fi
					fi

					# Print horizontal file separator line.
					if [ "$processed_files_count" -gt 0 ]
					then echo "$job_separator"
					else job_separator=$(printf '%*s' "$changed_terminal_width" " " | tr ' ' '-')
					fi

					# Set same folder for destination as source.
					directory=$(dirname "$path")
					folder="${directory#"$user_source_directory"}"
					if [ "$directory" = "$folder" ]
					then unset folder
					fi
					unset directory

					# Determine the operation based on --check parameter.
					if $CHECK_FLAG; then
						# Check files for errors.
						check_file "$path"
					else
						if [ -n "$folder" ]
						then destination="$input_destination$folder/"
						else destination="$input_destination"
						fi
						unset folder
						# Convert file.
						convert_file "$path" "$destination"
						unset destination
					fi

					# Count processed files.
					processed_files_count=$(( processed_files_count + 1 ))

				break # Valid extension found.
				fi
			done
			unset extension
		fi
		unset folder
	done
	unset path
}

# Program beginning:
# Enable debugging.
for script_argument in "$@"; do
	if [ "$script_argument" = "-d" ] || [ "$script_argument" = "--debug" ]; then
		unset script_argument
		if command -v shellcheck > /dev/null 2>&1
		then shellcheck "$0"
		fi
		PS4='$LINENO:'
		set -x
		break
	fi
done

# Record script start time.
script_start_time=$(date +%s)

# Check essential programs for script.
for program in ffprobe ffmpeg jq; do
	if ! command -v "$program" > /dev/null 2>&1; then
		error "$program is not installed. Please install it first"
		exit 1
	fi
done

# Check non esential programs for script.
# xmlstarlet is for editing kodi nfo files.
if command -v xmlstarlet > /dev/null 2>&1
then XMLSTARLET_EXIST_FLAG=true
else XMLSTARLET_EXIST_FLAG=false
fi

# tput and ttysize used for terminal width in horizontal job separation.
if command -v tput > /dev/null 2>&1
then terminal_width_command="tput cols"
elif command -v ttysize > /dev/null 2>&1
then terminal_width_command="ttysize | awk '{print \$1}'"
fi

# rsync is for copy kodi folders.
if command -v rsync > /dev/null 2>&1
then RSYNC_EXIST_FLAG=true
else RSYNC_EXIST_FLAG=false
fi

# Print verbose messages only when not given -h or --help script argument.
HELP_FLAG=false # Used to do not print messages in set_default_variables function.
for script_argument in "$@"; do
	if [ "$script_argument" = "-h" ] || [ "$script_argument" = "--help" ]; then
		HELP_FLAG=true
		break
	fi
done
unset script_argument

VERBOSE_FLAG=false # Print detail messages of constants and variables declaration in set_default_variables function.

# Constants declaration from file _arpas.cfg
config_file="$(basename "$0")"
config_file="$(dirname "$0")/_${config_file%.*}.cfg"
if [ -f "$config_file" ]
	then . "$config_file"
elif ! $HELP_FLAG
	then printf 'Do not found configuration file %s. Using default values.\n' "$config_file"
fi

# Overide user VERBOSE_FLAG from config file with user given parameter.
for script_argument in "$@"; do
	if [ "$script_argument" = "--verbose" ]; then
		VERBOSE_FLAG=true
		break
	fi
done
unset script_argument

# Fallback constants declaration (only if not set in _arpas.cfg file)
#set_default_variables "constant string" DEFAULT_SOURCE "/path/folder/" # or /path/folder/file.ext, used when not given with script parameters.
#set_default_variables "constant string" DEFAULT_MOVIE_DESTINATION "/path/to/movie/folder/" # Default destination for movie. Can be directory. Used when not given with script parameters.
#set_default_variables "constant string" DEFAULT_TV_SHOWS_DESTINATION "/path/to/TV show/folder/" # Default TV series directory. Used when not given with script parameters.
set_default_variables "constant string" LANGUAGES "lit eng rus" # Preferred and fallback languages. Script chooses language from left to right.
set_default_variables "constant string" CONVERT_AUDIO_CODEC libvorbis # Audio codec to convert unsupported codecs.
set_default_variables "variable string" EXTENSIONS ".mkv .avi .mka .mp4 .m2ts .ts" # Script supported file extensions.
set_default_variables "constant string" SUPPORTED_VIDEO_CODECS "h264 hevc av1 vp9 vp8" # Convert audio with these video codecs.
set_default_variables "constant string" SUPPORTED_AUDIO_CODECS "vorbis aac mp3 opus flac" # Do not convert audio with these audio codecs.

# Fallback global variables declaration.
set_default_variables integer terminal_width 80 # Terminal text width in symbols. Used when tput or ttysize not exist for job separator lenght.
#set_default_variables "numerical list" audio_track_user_choice "" # User chosen audio tracks list.
set_default_variables boolean OVERWRITE_FLAG false # Overwrite media files.
set_default_variables boolean CHECK_FLAG false # Check files for errors.
set_default_variables boolean FFMPEG_DEBUG_FLAG false # Debug ffmpeg.
set_default_variables boolean NO_VIDEO_FLAG false # Output only audio and subtitles.
set_default_variables boolean TEST_FLAG false # Dry run. Only print ffmpeg commands.
set_default_variables boolean SKIP_FLAG false # Skip files that do not need audio/subtitle conversation/removal.
unset variable_type variable_name default_value # Unset set_default_variables function variables.

# Global variables declaration.
total_size=0 # Total source file sizes
total_size_difference=0 # Total file size difference.
errors="" # Files with conversation/check errors.
messages_without_mistakes="" # Files without conversation/check errors.
size_difference=0 # Difference in bytes between source and destination files.
ffmpeg_run_time=0 # Time to complete one FFmpeg command in seconds.
processed_files_count=0 # Count processed files.
directories_count=0 # Checked directories number.
files_count=0 # Checked files number

# Set default source and destination.
source="$DEFAULT_SOURCE"
destination="$DEFAULT_TV_SHOWS_DESTINATION"

# Handle user parameters and overide config file.
while [ $# -gt 0 ]; do
	case "$1" in
		-a|--audio)
			shift
			# Collect numeric parameters for the -a flag.
			while [ $# -gt 0 ] && printf '%s' "$1" | grep -q '^[0-9]*$'; do
				if [ -z "$audio_track_user_choice" ]
				then audio_track_user_choice=$1
				else audio_track_user_choice="$audio_track_user_choice $1"
				fi
				shift
			done
			if [ $# -gt 0 ] && [ "$1" = "all" ]; then 
				audio_track_user_choice=$1
				shift
			fi
			;;
		-c|--check)
			CHECK_FLAG=true
			shift
			;;
		-d|--debug)
			shift # remove -d and --debug parameters from list.
			;;
		-df|--debugffmpeg)
			FFMPEG_DEBUG_FLAG=true
			shift
			;;
		-h|--help)
			echo "Usage:"
			printf './%s [-a index [index ...] [all]] [-c] [-d] [-df] [-o] [-s] [-t] [-v] [source] [destination]\n' "$(basename "$0")"
			echo "  -a, --audio		Specify audio tracks to keep (space-separated list of FFmpeg indexes or all)."
			echo "  -c, --check		Checks file for errors."
			echo "  -d, --debug		Enables script debugging."
			echo "  -df, --debugffmpeg	Enables FFMPEG debugging."
			echo "  -o, --overwrite	Overwrite all existing destination media files without prompt for each file."
			echo "  -s, --skip		Skip files that do not need audio/subtitle conversation/removal."
			echo "  -t, --test		Print only FFmepg commands (dry run)."
			echo "  -v, --video		Excludes video. Output only audio and subtitles."
			echo "  --verbose		Print additional configuration errors."
			echo "  If no source or destination are provided then defaults are used:"
			if [ -z "$DEFAULT_SOURCE" ] && [ -z "$DEFAULT_MOVIE_DESTINATION" ] && [ -z "$DEFAULT_TV_SHOWS_DESTINATION" ]
			then printf '  Default values can be set in "%s" file.\n' "$config_file"
			else
				if [ -n "$DEFAULT_SOURCE" ]
				then printf '\tDefault source set to: %s\n' "$DEFAULT_SOURCE"
				else echo "	Default source is not set."
				fi
				if [ -n "$DEFAULT_MOVIE_DESTINATION" ]
				then printf '\tDefault destination for movies set to: %s\n' "$DEFAULT_MOVIE_DESTINATION"
				else echo "	Default destination for movies is not set."
				fi
				if [ -n "$DEFAULT_TV_SHOWS_DESTINATION" ]
				then printf '\tDefault destination for TV shows set to: %s\n' "$DEFAULT_TV_SHOWS_DESTINATION"
				else echo "	Default destination for TV shows is not set."
				fi
			fi
			echo "  If one parameter is provided, it is considered as the source."
			echo "  If two parameters are provided the first is source, second is destination."
			echo "  Source can be file or directory."
			echo "  Destination can be only directory."
			[ -n "$EXTENSIONS" ] && printf '  Supported files extensions: %s\n' "$EXTENSIONS"
			if [ -n "$LANGUAGES" ]; then
				echo "  Languages selection priority:"
				for language in $LANGUAGES;do
					language_number=$((language_number + 1))
					printf "\t\t\t\t%s\n" "$language_number. $language"
				done
			fi
			echo "Examples:"
			printf '  ./%s				# Use default source and destination.\n' "$(basename "$0")"
			printf '  ./%s /path/to/file.ext		# Use specified source and default destination.\n' "$(basename "$0")"
			printf '  ./%s -c /path/to/folder/	# Check specified folder for errors.\n' "$(basename "$0")"
			printf '  ./%s -a 1 3 /path/to/file.ext	# Select 1 and 3 audio tracks. Use specified source and default destination.\n' "$(basename "$0")"
			printf '  ./%s -v /path/to/folder/	# Use specified source and default destination to output all audio tracks.\n' "$(basename "$0")"
			printf '  ./%s -a all			# Use default source destination to output all selected language audio tracks.\n' "$(basename "$0")"
			printf '  ./%s -t /path/to/file.ext	# Dry run without actual conversation.\n' "$(basename "$0")"
			printf '  ./%s -s /path/to/folder		# Skip files and use specified source and default destination.\n' "$(basename "$0")"
			exit
			;;
		-o|--overwrite)
			OVERWRITE_FLAG=true
			shift
			;;
		-s|--skip)
			SKIP_FLAG=true
			shift
			;;
		-t|--test)
			TEST_FLAG=true
			shift
			;;
		-v|--video)
			NO_VIDEO_FLAG=true
			shift
			;;
		--verbose)
			VERBOSE_FLAG=true
			shift
			;;
		*)
			if [ $# -eq 1 ]; then
				# One parameter provided, use it as the source.
				source=$1
			elif [ $# -eq 2 ]; then
				# Two parameters provided, use the first as the source and the second as the destination.
				source="$1"
				destination="$2"
			else
				# More than two parameters provided, treat as error.
				echo "⚠️ Error in given arguments:"
				for script_argument in "$@"; do
					argument_number=$(( argument_number + 1 ))
					printf '%s. %s\n' "$argument_number" "$script_argument"
				done
				# Print script usage.
				exec sh "$0" --help
			fi
			break
	esac
done
unset language script_argument argument_number language

# Confirm if the last character of $input_destination is '/'.
if [ -n "$destination" ]
then input_destination=$(confirm_last_character "$destination" "/")
fi

# Check more file extensions than convert.
if $CHECK_FLAG; then
#	echo "Run ffmpeg -formats and extract the formats. Please wait..."
#	# Run ffmpeg -formats and extract the formats
#	EXTENSIONS=$(ffmpeg -demuxers -hide_banner | tail -n +5 | cut -d' ' -f4 | xargs -i{} ffmpeg -hide_banner -h demuxer={} | grep 'Common extensions' | cut -d' ' -f7 | tr ',' $'\n' | tr -d '.'))
#	# Because very slow extract formats it is faster use baked variable.
	EXTENSIONS=".mkv .avi .mp4 .m2ts .ts .mka .aac .ac3 .mov .mp2 .mp3 .ogg .vc1 .dss .dts .eac3 .flac .flv .hevc .m2a .m4a .m4v .mks .3g2 .3gp .aa3"
fi

# audio_track_user_choice is set by script argument or config file.
if [ -n "$audio_track_user_choice" ]
then AUDIO_FLAG=true
else AUDIO_FLAG=false
fi

# Check if user given source is file or directory.
if [ -f "$source" ]; then
	user_source_directory=$(dirname "$source")"/"
	process_directory "$source"
	exit 0 # Exit without messages output.
# If source is directory then remember user file paths.
elif [ -d "$source" ]; then
	# Confirm if the last character of $source is '/'.
	source=$(confirm_last_character "$source" "/")

	# Directories inputed by user or defaults.
	user_source_directory="$source"
	directories_count=1
	process_directory "$source"
else
	if [ "$source" = "$DEFAULT_SOURCE" ]
	then printf '\e[38;5;196m⚠️ Default source "%s" does not exist or is not a media file. Change configuration file "%s" or parse source as script parameter.\e[0m\n' "$source" "$config_file"
	elif [ -n "$source" ]
	then printf '\e[38;5;196m⚠️ "%s" does not exist or is not a media file. Use files with %s extensions or directory.\e[0m\n' "$source" "$EXTENSIONS"
	fi
	# Print script usage.
	exec sh "$0" --help
fi

# Output messages only if more than 1 file processed.
if [ "$processed_files_count" -gt 1 ]; then

	# Output successful FFmpeg commands.
	if [ -n "$messages_without_mistakes" ]; then
		printf '%s\n' "$job_separator"
		if $CHECK_FLAG
			then printf '\e[92m✅ Successful checks:\e[0m\n'
		elif $TEST_FLAG
			then printf '\e[92mAll FFmpeg commands:\e[0m\n'
		else
			printf '\e[92m✅ Successful conversations:\e[0m\n'
		fi
		printf '%b\n' "$messages_without_mistakes"
	fi

	# Output warnings
	if [ -n "$warnings" ]; then
		printf '%s\n' "$job_separator"
		printf '\e[38;5;220m! Warnings:\e[0m\n'
		printf '%b\n' "$warnings"
	fi

	# Output errors.
	if [ -n "$errors" ]; then
		printf '%s\n' "$job_separator"
		printf '\e[38;5;196m⚠️ Errors:\e[0m\n'
		printf '%b\n' "$errors"
	fi

	# Record the end time.
	script_end_time=$(date +%s)

	# Calculate the difference in seconds.
	script_execution_time=$((script_end_time - script_start_time))

	# Format the execution time using date command.
	script_execution_time=$(date -u -d @"$script_execution_time" +"%T")

	if $TEST_FLAG
		then if [ "$directories_count" -le 1 ]
				then  printf 'Found %s media files amongst %s files and it took %s.\n' "$processed_files_count" "$files_count" "$script_execution_time"
			 else printf 'Found %s media files in %s folders with %s files and it took %s.\n' "$processed_files_count" "$directories_count" "$files_count" "$script_execution_time"
			 fi
	elif $CHECK_FLAG
		then printf '%s files check complete in %s.\n' "$processed_files_count" "$script_execution_time"
	else
		if [ "$total_size" -gt 0 ]; then 
			total_size_difference_percents=$(awk "BEGIN {printf \"%.f\",${total_size_difference}*100/$total_size}")
			printf 'Total saved %s %s%% for %s media files and it took %s to do so.\n' "$(human_readable_size "$total_size_difference")" "$total_size_difference_percents" "$processed_files_count" "$script_execution_time"
		else
			printf 'Not saved any storage space for %s media files, but it took %s to do so.\n' "$processed_files_count" "$script_execution_time"
		fi
	fi
fi