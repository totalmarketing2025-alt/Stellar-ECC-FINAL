# Windows-only backports. Do not edit Flutter's shared Pub cache or change
# the native dependency set on the other platforms.
function(stellar_replace_plugin_file target original replacement)
  get_target_property(files ${target} SOURCES)
  list(FIND files "${original}" idx)
  if(idx EQUAL -1)
    message(FATAL_ERROR "Recheck the ${target} compatibility patch for ${original}")
  endif()
  list(REMOVE_AT files ${idx})
  list(APPEND files "${replacement}")
  set_property(TARGET ${target} PROPERTY SOURCES "${files}")
  message(STATUS "Stellar: using ${target} backport for ${original}")
endfunction()

function(stellar_pinned_plugin target version output)
  get_target_property(root ${target} SOURCE_DIR)
  file(STRINGS "${root}/../pubspec.yaml" line REGEX "^version: " LIMIT_COUNT 1)
  string(STRIP "${line}" line)
  if(NOT line STREQUAL "version: ${version}")
    message(STATUS "Stellar: skip ${target} ${version} backport for ${line}")
    set(${output} "" PARENT_SCOPE)
    return()
  endif()
  set(${output} "${root}" PARENT_SCOPE)
endfunction()

# 4.3.0 gives two owning pointers the same global event handler. This is
# upstream Blue Fire commit 992d50748e6d32a0a292d4f32d0905b7eca02ad1,
# the single changed file under packages/audioplayers_windows. MIT license
# retained next to the source. Remove after a compatible plugin upgrade.
stellar_pinned_plugin(audioplayers_windows_plugin 4.3.0 audio_dir)
if(audio_dir)
  target_include_directories(audioplayers_windows_plugin PRIVATE "${audio_dir}")
  stellar_replace_plugin_file(audioplayers_windows_plugin
    "audioplayers_windows_plugin.cpp"
    "${CMAKE_CURRENT_LIST_DIR}/audioplayers/audioplayers_windows_plugin.cpp")
endif()

# A receiving transceiver may have a track without an associated MediaStream.
# The desktop plugin normally searches only remote streams. Consult its own
# receiver list as a fallback when the caller supplies an exact track ID.
stellar_pinned_plugin(flutter_webrtc_plugin 0.11.7 rtc_dir)
if(rtc_dir)
  set(relative "../common/cpp/src/flutter_peerconnection.cc")
  set(input "${rtc_dir}/${relative}")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${input}")
  file(READ "${input}" source)
  string(REPLACE "\r\n" "\n" source "${source}")
  set(marker [=[  return nullptr;
}

void FlutterPeerConnectionObserver::RemoveStreamForId]=])
  set(lookup [=[  if (peerconnection_ && !id.empty()) {
    const auto receivers = peerconnection_->receivers();
    for (auto receiver : receivers.std_vector()) {
      auto track = receiver->track();
      if (track && track->id().std_string() == id) return track;
    }
  }
]=])
  string(REPLACE "${marker}" "${lookup}${marker}" fixed "${source}")
  if(fixed STREQUAL source)
    message(FATAL_ERROR "Recheck the WebRTC receiver lookup for this SDK")
  endif()
  set(out "${CMAKE_CURRENT_BINARY_DIR}/stellar_peerconnection.cc")
  file(WRITE "${out}" "${fixed}")
  stellar_replace_plugin_file(flutter_webrtc_plugin "${relative}" "${out}")
endif()
