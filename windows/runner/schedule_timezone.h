// SPDX-License-Identifier: MIT
#ifndef RUNNER_SCHEDULE_TIMEZONE_H_
#define RUNNER_SCHEDULE_TIMEZONE_H_

#include <windows.h>

#include <cstdint>
#include <string>

struct ScheduleTimeZoneResult {
  std::string name;
  const char* error = nullptr;
};

// Use the OS's Windows-to-IANA mapping rather than a current-offset guess:
// offsets cannot preserve future DST transitions. ICU ships with Windows 10
// 1703+; older/missing system ICU is an explicit, content-free refusal.
inline ScheduleTimeZoneResult ReadScheduleTimeZone() {
  DYNAMIC_TIME_ZONE_INFORMATION zone{};
  if (GetDynamicTimeZoneInformation(&zone) == TIME_ZONE_ID_INVALID ||
      zone.TimeZoneKeyName[0] == L'\0') {
    return {{}, "schedule_timezone_unavailable"};
  }
  if (zone.DynamicDaylightTimeDisabled && zone.DaylightDate.wMonth != 0 &&
      zone.DaylightBias != 0) {
    // An IANA zone would silently re-enable the DST the user disabled.
    return {{}, "schedule_timezone_dst_disabled"};
  }
  const HMODULE icu = LoadLibraryExW(L"icu.dll", nullptr,
                                    LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!icu) return {{}, "schedule_timezone_unavailable"};
  using MapZone = int32_t(__cdecl*)(const uint16_t*, int32_t, const char*,
                                   uint16_t*, int32_t, int32_t*);
  const auto map_zone = reinterpret_cast<MapZone>(
      GetProcAddress(icu, "ucal_getTimeZoneIDForWindowsID"));
  if (!map_zone) {
    FreeLibrary(icu);
    return {{}, "schedule_timezone_unavailable"};
  }
  // CLDR's world mapping is used when Windows has no ISO country selection.
  char region[4] = "001";
  wchar_t country[4]{};
  if (GetGeoInfoW(GetUserGeoID(GEOCLASS_NATION), GEO_ISO2, country, 4, 0) == 3 &&
      country[0] >= L'A' && country[0] <= L'Z' &&
      country[1] >= L'A' && country[1] <= L'Z') {
    region[0] = static_cast<char>(country[0]);
    region[1] = static_cast<char>(country[1]);
    region[2] = '\0';
  }
  uint16_t mapped[128]{};
  int32_t status = 0;
  const int32_t length = map_zone(
      reinterpret_cast<const uint16_t*>(zone.TimeZoneKeyName), -1, region,
      mapped, 128, &status);
  FreeLibrary(icu);
  if (status > 0 || length <= 0 || length >= 128) {
    return {{}, "schedule_timezone_invalid"};
  }
  std::string name;
  for (int32_t index = 0; index < length; ++index) {
    if (mapped[index] > 0x7f) return {{}, "schedule_timezone_invalid"};
    name.push_back(static_cast<char>(mapped[index]));
  }
  return {name, nullptr};
}

#endif  // RUNNER_SCHEDULE_TIMEZONE_H_
