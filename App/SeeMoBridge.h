#ifndef SeeMoBridge_h
#define SeeMoBridge_h
#define BUILD_FOR_IN_HOUSE_USE 0
#define BUILD_FOR_EXTERNAL_PARTNER_USE 1
#define BUILD_FOR_WHO BUILD_FOR_EXTERNAL_PARTNER_USE
#import <ACNBasicCommunication/BCManager.h>
#import <ACNBasicCommunication/BCusb01.h>
#import <ACNBasicCommunication/BCusb01Assist.h>
#import <ACNBasicCommunication/BCRtmsMediaDescp.h>

// Public SDK ivars are unavailable as Swift properties. No KVC or guessed layout.
static inline uint64_t SMRawPTS(BCRtmsMediaDescp *value) { return value->timeStamp; }
static inline BOOL SMPTSFlipped(BCRtmsMediaDescp *value) { return value->timeStampFlip; }
static inline int SMWidth(BCRtmsVideoDescp *value) { return value->wid; }
static inline int SMHeight(BCRtmsVideoDescp *value) { return value->hei; }
#endif
