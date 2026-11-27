import urlTools from './urlTools'

export interface ImportSheetInfo {
  status: string
  message: string
  userName: string
  userPhone: string
  userUid: number
  userPic: string
}

export function idleImportState(): ImportSheetInfo {
  return { status: 'idle', message: '', userName: '', userPhone: '', userUid: 0, userPic: '' }
}

export function parseImportPhone(uri: string): string {
  return urlTools.parseUrlParams(uri)['phone'] ?? ''
}
