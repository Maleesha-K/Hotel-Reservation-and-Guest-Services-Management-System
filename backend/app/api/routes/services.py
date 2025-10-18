"""
Service Routes
Handles service requests and usage tracking
"""
from fastapi import APIRouter, HTTPException, status, Depends
from typing import Dict, Any, List
from datetime import datetime
import pymysql
import logging

from app.models.schemas import (
    ServiceResponse, ServiceUsageCreate, ServiceUsageResponse, ResponseModel
)
from app.database.connection import DatabaseOperations, Database
from app.database.queries import ServiceQueries, ServiceUsageQueries, BookingQueries, LogQueries
from app.api.dependencies import get_current_user, require_role

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/services", tags=["Services"])


@router.get("", response_model=List[ServiceResponse])
async def get_all_services(current_user: Dict[str, Any] = Depends(get_current_user)):
    """
    Get all available services
    
    Available to: All authenticated users
    """
    try:
        services = DatabaseOperations.execute_query(
            ServiceQueries.GET_ALL_SERVICES,
            fetch_all=True
        )
        
        return services
        
    except Exception as e:
        logger.error(f"Failed to get services: {e}")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to retrieve services"
        )


@router.get("/{service_id}", response_model=ServiceResponse)
async def get_service(
    service_id: int,
    current_user: Dict[str, Any] = Depends(get_current_user)
):
    """
    Get service by ID
    
    Available to: All authenticated users
    """
    try:
        service = DatabaseOperations.execute_query(
            ServiceQueries.GET_SERVICE_BY_ID,
            (service_id,),
            fetch_one=True
        )
        
        if not service:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Service not found"
            )
        
        return service
        
    except pymysql.err.InternalError as e:
        # Map DB validation errors to 400
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=str(e)
        )
    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Failed to get service: {e}")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to retrieve service"
        )


@router.post("/usage", response_model=ResponseModel, dependencies=[Depends(require_role("Admin", "Manager", "Reception", "Staff"))])
async def create_service_usage(
    usage_data: ServiceUsageCreate,
    current_user: Dict[str, Any] = Depends(get_current_user)
):
    """
    Record service usage for a booking
    
    Available to: Admin, Manager, Reception, Staff
    """
    try:
        # Delegate validations and creation to stored procedure
        with Database.get_db_connection() as conn:
            cursor = conn.cursor()
            cursor.execute(
                "CALL sp_AddServiceToBooking(%s,%s,%s)",
                (usage_data.bookingID, usage_data.serviceID, usage_data.quantity)
            )
            result = cursor.fetchone()
            conn.commit()
            cursor.close()

        usage_id = result.get('UsageID') if result else None
        logger.info(f"Service usage recorded via SP: {usage_id}")

        return {
            "success": True,
            "message": result.get('Message') if result else "Service usage recorded successfully",
            "data": {"usageID": usage_id, "totalCharge": result.get('TotalCharge') if result else None}
        }
        
    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Failed to record service usage: {e}")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to record service usage"
        )


@router.get("/usage/booking/{booking_id}", response_model=List[ServiceUsageResponse])
async def get_services_by_booking(
    booking_id: int,
    current_user: Dict[str, Any] = Depends(get_current_user)
):
    """
    Get all services used for a specific booking
    
    Available to: All authenticated users
    """
    try:
        services = DatabaseOperations.execute_query(
            ServiceUsageQueries.GET_SERVICES_BY_BOOKING,
            (booking_id,),
            fetch_all=True
        )
        
        return services
        
    except Exception as e:
        logger.error(f"Failed to get service usage: {e}")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to retrieve service usage"
        )


@router.get("/usage/{usage_id}", response_model=ServiceUsageResponse)
async def get_service_usage(
    usage_id: int,
    current_user: Dict[str, Any] = Depends(get_current_user)
):
    """
    Get service usage by ID
    
    Available to: All authenticated users
    """
    try:
        usage = DatabaseOperations.execute_query(
            ServiceUsageQueries.GET_SERVICE_USAGE_BY_ID,
            (usage_id,),
            fetch_one=True
        )
        
        if not usage:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Service usage not found"
            )
        
        return usage
        
    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Failed to get service usage: {e}")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to retrieve service usage"
        )